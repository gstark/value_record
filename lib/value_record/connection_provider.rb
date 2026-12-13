# frozen_string_literal: true

require "weakref"

module ValueRecord
  class ConnectionProvider
    OwnerToken = Struct.new(:thread)
    private_constant :OwnerToken

    def self.from_config(config, connector: nil)
      config = Config.new(**config) if config.is_a?(Hash)
      new(pool: ConnectionPool.new(config, connector:))
    end

    def self.from_connection(connection)
      new(connection:)
    end

    private_class_method :new

    def initialize(pool: nil, connection: nil)
      @pool = pool
      return if owned?

      @connection = connection
      @owner_id = nil
      @owner_ref = nil
      @owner_thread = nil
      # Fiber[] storage is copied into child Fibers, so ownership is keyed by the Fiber itself.
      @fiber_owners = ObjectSpace::WeakKeyMap.new
      @depth = 0
      @closed = false
      @mutex = Mutex.new
      @available = ConditionVariable.new
      @pid = Process.pid
    end

    def owned?
      !@pool.nil?
    end

    def with_connection(&block)
      return @pool.with_connection(&block) if owned?
      raise ArgumentError, "A block is required" unless block

      acquired = false
      pushed_owner = false
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = acquire
        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        release(pushed_owner) if acquired
      end
    end

    def try_with_connection
      return nil if owned?

      acquired = false
      pushed_owner = false
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = try_acquire
        return nil if pushed_owner.nil?

        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        release(pushed_owner) if acquired
      end
    end

    def close
      return @pool.close if owned?

      @mutex.synchronize do
        reset_on_fork!
        @closed = true
        @available.broadcast
      end
      nil
    end

    def closed?
      owned? ? @pool.closed? : @mutex.synchronize { @closed }
    end

    def held_by_current_thread?
      return @pool.held_by_current_thread? if owned?

      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        token = fiber_owner_token
        !token.nil? && @owner_id == token.object_id
      end
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    # Callers must hold @mutex.
    def fiber_owner_token
      token = @fiber_owners[Fiber.current]
      (token && token.thread.equal?(Thread.current)) ? token : nil
    end

    def reset_on_fork!
      return if @pid == Process.pid

      @pid = Process.pid
      @owner_id = nil
      @owner_ref = nil
      @owner_thread = nil
      @fiber_owners = ObjectSpace::WeakKeyMap.new
      @depth = 0
      # A borrowed PG::Connection socket belongs to the parent process and must not be reused after fork.
      @closed = true
      @available = ConditionVariable.new
    end

    def reap_abandoned_owner!
      return unless @owner_id && @owner_ref && !@owner_ref.weakref_alive?

      @owner_id = nil
      @owner_ref = nil
      @owner_thread = nil
      @fiber_owners.clear
      @depth = 0
      rollback_abandoned_vr_transaction!
      @available.broadcast
    end

    def rollback_abandoned_vr_transaction!
      return if disconnected? || @connection.nil? || @connection.frozen?
      return unless @connection.instance_variable_defined?(:@vr_tx_marker)

      marker = @connection.instance_variable_get(:@vr_tx_marker)
      return unless marker && marker.provider_id == object_id && !marker.frame_ref.weakref_alive?

      if defined?(::PG::PQTRANS_INTRANS) && @connection.respond_to?(:transaction_status)
        status = @connection.transaction_status
        if status == ::PG::PQTRANS_INTRANS || status == ::PG::PQTRANS_INERROR
          @connection.exec("ROLLBACK")&.clear
        end
      end
      @connection.instance_variable_set(:@vr_tx_marker, nil)
    rescue ::PG::Error
      @connection.instance_variable_set(:@vr_tx_marker, nil) if @connection && !@connection.frozen?
      nil
    end

    def acquire
      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        existing_id = fiber_owner_token&.object_id
        while @owner_id && @owner_id != existing_id && !@closed && !disconnected?
          # Without a scheduler, the owning Fiber cannot run while this Fiber waits.
          if @owner_thread.equal?(Thread.current) && Fiber.scheduler.nil?
            raise ConnectionError, "Borrowed connection is already held by another Fiber on the current thread"
          end

          Thread.handle_interrupt(Object => :immediate) do
            @available.wait(@mutex, 0.05)
          end
          reset_on_fork!
          reap_abandoned_owner!
        end
        if @closed || disconnected?
          @available.broadcast
          raise ConnectionClosedError, "Borrowed connection is closed"
        end

        claim(existing_id)
      end
    end

    def try_acquire
      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        existing_id = fiber_owner_token&.object_id
        return nil if @closed || disconnected?
        return nil if @owner_id && @owner_id != existing_id

        claim(existing_id)
      end
    end

    # Returns true when this call became the owner, false for a re-entrant call.
    def claim(existing_id)
      if @owner_id && @owner_id == existing_id
        @depth += 1
        return false
      end

      token = OwnerToken.new(Thread.current)
      @owner_id = token.object_id
      @owner_ref = WeakRef.new(token)
      @owner_thread = Thread.current
      @fiber_owners[Fiber.current] = token
      @depth = 1
      true
    end

    def release(pushed_owner)
      @mutex.synchronize do
        if @pid != Process.pid
          reset_on_fork!
          return
        end
        owner = fiber_owner_token&.object_id
        @fiber_owners.delete(Fiber.current) if pushed_owner
        return unless owner && owner == @owner_id

        @depth -= 1
        if @depth <= 0
          @depth = 0
          @owner_id = nil
          @owner_ref = nil
          @owner_thread = nil
          if @closed || disconnected?
            @available.broadcast
          else
            @available.signal
          end
        end
      end
    end

    def disconnected?
      (@connection.respond_to?(:finished?) && @connection.finished?) ||
        (@connection.respond_to?(:closed?) && @connection.closed?)
    end
  end
end
