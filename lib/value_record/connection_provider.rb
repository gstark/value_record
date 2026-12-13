# frozen_string_literal: true

require "weakref"

module ValueRecord
  class ConnectionProvider
    OwnerToken = Struct.new(:thread)
    private_constant :OwnerToken

    # Shared per-connection lock state so multiple borrowed adapters wrapping
    # the same PG::Connection serialize access and cannot interleave on one socket.
    class BorrowedLock
      def initialize
        @owner_id = nil
        @owner_ref = nil
        @owner_thread = nil
        # Fiber[] storage is copied into child Fibers, so ownership is keyed by the Fiber itself.
        @fiber_owners = ObjectSpace::WeakKeyMap.new
        @depth = 0
        @mutex = Mutex.new
        @available = ConditionVariable.new
        @pid = Process.pid
      end

      def synchronize(&block)
        @mutex.synchronize(&block)
      end

      def broadcast
        @available.broadcast
      end

      def reset_on_fork!
        return if @pid == Process.pid

        @pid = Process.pid
        @owner_id = nil
        @owner_ref = nil
        @owner_thread = nil
        @fiber_owners = ObjectSpace::WeakKeyMap.new
        @depth = 0
        @available = ConditionVariable.new
      end

      def held_by_current_fiber?(connection)
        @mutex.synchronize do
          yield if block_given?
          reset_on_fork!
          reap_abandoned_owner!(connection)
          token = fiber_owner_token
          !token.nil? && @owner_id == token.object_id
        end
      end

      def acquire(connection, closed_check:)
        @mutex.synchronize do
          yield if block_given?
          reset_on_fork!
          reap_abandoned_owner!(connection)
          existing_id = fiber_owner_token&.object_id
          while @owner_id && @owner_id != existing_id && !closed_check.call && !disconnected?(connection)
            # Without a scheduler, the owning Fiber cannot run while this Fiber waits.
            if @owner_thread.equal?(Thread.current) && Fiber.scheduler.nil?
              raise ConnectionError, "Borrowed connection is already held by another Fiber on the current thread"
            end

            Thread.handle_interrupt(Object => :immediate) do
              @available.wait(@mutex, 0.05)
            end
            yield if block_given?
            reset_on_fork!
            reap_abandoned_owner!(connection)
          end
          if closed_check.call || disconnected?(connection)
            @available.broadcast
            raise ConnectionClosedError, "Borrowed connection is closed"
          end

          claim(existing_id)
        end
      end

      def try_acquire(connection, closed_check:)
        @mutex.synchronize do
          yield if block_given?
          reset_on_fork!
          reap_abandoned_owner!(connection)
          existing_id = fiber_owner_token&.object_id
          return nil if closed_check.call || disconnected?(connection)
          return nil if @owner_id && @owner_id != existing_id

          claim(existing_id)
        end
      end

      def release(connection, pushed_owner, closed_check:)
        @mutex.synchronize do
          if @pid != Process.pid
            yield if block_given?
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
            if closed_check.call || disconnected?(connection)
              @available.broadcast
            else
              @available.signal
            end
          end
        end
      end

      private

      # Callers must hold @mutex.
      def fiber_owner_token
        token = @fiber_owners[Fiber.current]
        (token && token.thread.equal?(Thread.current)) ? token : nil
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

      def reap_abandoned_owner!(connection)
        return unless @owner_id && @owner_ref && !@owner_ref.weakref_alive?

        @owner_id = nil
        @owner_ref = nil
        @owner_thread = nil
        @fiber_owners.clear
        @depth = 0
        rollback_abandoned_vr_transaction!(connection)
        @available.broadcast
      end

      def rollback_abandoned_vr_transaction!(connection)
        return if disconnected?(connection) || connection.nil? || connection.frozen?
        return unless connection.instance_variable_defined?(:@vr_tx_marker)

        marker = connection.instance_variable_get(:@vr_tx_marker)
        return if marker.nil? || (!marker.poisoned && marker.frame_ref&.weakref_alive?)

        begin
          if connection_in_transaction?(connection)
            connection.exec("ROLLBACK")&.clear
          end
        rescue ::PG::Error
          nil
        ensure
          if connection_in_transaction?(connection)
            poisoned = marker.respond_to?(:with) ? marker.with(frame_ref: nil, poisoned: true) : marker
            connection.instance_variable_set(:@vr_tx_marker, poisoned)
          else
            connection.instance_variable_set(:@vr_tx_marker, nil)
          end
        end
      end

      def connection_in_transaction?(connection)
        return false unless defined?(::PG::PQTRANS_INTRANS) && defined?(::PG::PQTRANS_INERROR)
        return false if disconnected?(connection)
        return false unless connection.respond_to?(:transaction_status)

        status = connection.transaction_status
        status == ::PG::PQTRANS_INTRANS || status == ::PG::PQTRANS_INERROR
      rescue ::PG::Error
        false
      end

      def disconnected?(connection)
        (connection.respond_to?(:finished?) && connection.finished?) ||
          (connection.respond_to?(:closed?) && connection.closed?)
      end
    end
    private_constant :BorrowedLock

    @shared_locks_mutex = Mutex.new
    @shared_locks = ObjectSpace::WeakKeyMap.new
    @shared_locks_pid = Process.pid

    def self.shared_lock_for(connection)
      return BorrowedLock.new if connection.nil?

      @shared_locks_mutex.synchronize do
        if @shared_locks_pid != Process.pid
          @shared_locks_pid = Process.pid
          @shared_locks = ObjectSpace::WeakKeyMap.new
        end
        @shared_locks[connection] ||= BorrowedLock.new
      end
    rescue ArgumentError
      BorrowedLock.new
    end
    private_class_method :shared_lock_for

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
      @lock = self.class.send(:shared_lock_for, connection)
      @closed = false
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
      closed_check = -> { @closed }
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = @lock.acquire(@connection, closed_check:) { reset_on_fork! }
        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        @lock.release(@connection, pushed_owner, closed_check:) { reset_on_fork! } if acquired
      end
    end

    def try_with_connection
      return nil if owned?

      acquired = false
      pushed_owner = false
      closed_check = -> { @closed }
      Thread.handle_interrupt(Object => :never) do
        pushed_owner = @lock.try_acquire(@connection, closed_check:) { reset_on_fork! }
        return nil if pushed_owner.nil?

        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        @lock.release(@connection, pushed_owner, closed_check:) { reset_on_fork! } if acquired
      end
    end

    def close
      return @pool.close if owned?

      @lock.synchronize do
        reset_on_fork!
        @closed = true
        @lock.broadcast
      end
      nil
    end

    def closed?
      owned? ? @pool.closed? : @lock.synchronize { @closed }
    end

    def held_by_current_thread?
      return @pool.held_by_current_thread? if owned?

      @lock.held_by_current_fiber?(@connection) { reset_on_fork! }
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def reset_on_fork!
      return if @pid == Process.pid

      @pid = Process.pid
      # A borrowed PG::Connection socket belongs to the parent process and must not be reused after fork.
      @closed = true
      @lock.reset_on_fork!
    end
  end
end
