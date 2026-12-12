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
      previous_owners = Fiber[:value_record_owners]
      pushed_owner = false
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = acquire(previous_owners)
        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        Fiber[:value_record_owners] = previous_owners if pushed_owner
        release if acquired
      end
    end

    def try_with_connection
      return nil if owned?

      acquired = false
      previous_owners = Fiber[:value_record_owners]
      pushed_owner = false
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = try_acquire(previous_owners)
        return nil if pushed_owner.nil?

        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        Fiber[:value_record_owners] = previous_owners if pushed_owner
        release if acquired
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

      token = current_owner_token
      return false unless token

      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        @owner_id == token.object_id
      end
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def current_owner_token
      token = Fiber[:value_record_owners]&.[](object_id)
      (token && token.thread.equal?(Thread.current)) ? token : nil
    end

    def set_owner_token(previous_owners, token)
      updated = previous_owners ? previous_owners.dup : {}
      updated[object_id] = token
      Fiber[:value_record_owners] = updated.freeze
    end

    def reset_on_fork!
      return if @pid == Process.pid

      @pid = Process.pid
      @owner_id = nil
      @owner_ref = nil
      @depth = 0
      # A borrowed PG::Connection socket belongs to the parent process and must not be reused after fork.
      @closed = true
      @available = ConditionVariable.new
    end

    def reap_abandoned_owner!
      return unless @owner_id && @owner_ref && !@owner_ref.weakref_alive?

      @owner_id = nil
      @owner_ref = nil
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

    def acquire(previous_owners)
      existing = current_owner_token
      existing_id = existing&.object_id
      new_token = nil
      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        while @owner_id && @owner_id != existing_id && !@closed && !disconnected?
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

        if @owner_id && @owner_id == existing_id
          @depth += 1
        else
          new_token = OwnerToken.new(Thread.current)
          @owner_id = new_token.object_id
          @owner_ref = WeakRef.new(new_token)
          @depth = 1
        end
      end
      if new_token
        set_owner_token(previous_owners, new_token)
        true
      else
        false
      end
    end

    def try_acquire(previous_owners)
      existing = current_owner_token
      existing_id = existing&.object_id
      new_token = nil
      @mutex.synchronize do
        reset_on_fork!
        reap_abandoned_owner!
        return nil if @closed || disconnected?
        return nil if @owner_id && @owner_id != existing_id

        if @owner_id && @owner_id == existing_id
          @depth += 1
        else
          new_token = OwnerToken.new(Thread.current)
          @owner_id = new_token.object_id
          @owner_ref = WeakRef.new(new_token)
          @depth = 1
        end
      end
      if new_token
        set_owner_token(previous_owners, new_token)
        true
      else
        false
      end
    end

    def release
      @mutex.synchronize do
        if @pid != Process.pid
          reset_on_fork!
          return
        end
        @depth -= 1
        if @depth <= 0
          @depth = 0
          @owner_id = nil
          @owner_ref = nil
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
