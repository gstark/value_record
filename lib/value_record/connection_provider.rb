# frozen_string_literal: true

require "weakref"

module ValueRecord
  class ConnectionProvider
    OwnerToken = Struct.new(:thread, :weak_ref)
    INTERRUPT_NEVER = {Object => :never}.freeze
    INTERRUPT_IMMEDIATE = {Object => :immediate}.freeze
    private_constant :OwnerToken, :INTERRUPT_NEVER, :INTERRUPT_IMMEDIATE

    # Shared per-connection lock state so multiple borrowed adapters wrapping
    # the same PG::Connection serialize access and cannot interleave on one socket.
    class BorrowedLock
      def initialize
        @owner_id = nil
        @owner_ref = nil
        @owner_thread = nil
        # Fiber[] storage is copied into child Fibers, so ownership is keyed by the Fiber itself.
        @fiber_tokens = ObjectSpace::WeakKeyMap.new
        @depth = 0
        @waiters = 0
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
        @fiber_tokens = ObjectSpace::WeakKeyMap.new
        @depth = 0
        @waiters = 0
        @available = ConditionVariable.new
      end

      def held_by_current_fiber?(connection, provider)
        @mutex.synchronize do
          provider.send(:reset_on_fork!)
          reset_on_fork!
          reap_abandoned_owner!(connection)
          token = existing_fiber_token
          !token.nil? && @owner_id == token.object_id
        end
      end

      def acquire(connection, provider)
        @mutex.synchronize do
          closed = provider.send(:closed_after_fork_check?)
          reset_on_fork!
          reap_abandoned_owner!(connection)
          token = fiber_token
          token_id = token.object_id
          while @owner_id && @owner_id != token_id && !closed && !disconnected?(connection)
            # Without a scheduler, the owning Fiber cannot run while this Fiber waits.
            if @owner_thread.equal?(Thread.current) && Fiber.scheduler.nil?
              raise ConnectionError, "Borrowed connection is already held by another Fiber on the current thread"
            end

            @waiters += 1
            begin
              Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
                @available.wait(@mutex, 0.05)
              end
            ensure
              @waiters -= 1
            end
            closed = provider.send(:closed_after_fork_check?)
            reset_on_fork!
            reap_abandoned_owner!(connection)
            token = fiber_token
            token_id = token.object_id
          end
          if closed || disconnected?(connection)
            @available.broadcast if @waiters > 0
            raise ConnectionClosedError, "Borrowed connection is closed"
          end

          claim(token, token_id)
        end
      end

      def try_acquire(connection, provider)
        @mutex.synchronize do
          closed = provider.send(:closed_after_fork_check?)
          reset_on_fork!
          reap_abandoned_owner!(connection)
          return nil if closed || disconnected?(connection)

          token = fiber_token
          token_id = token.object_id
          return nil if @owner_id && @owner_id != token_id

          claim(token, token_id)
        end
      end

      def release(connection, provider)
        @mutex.synchronize do
          if @pid != Process.pid
            provider.send(:reset_on_fork!)
            reset_on_fork!
            return
          end
          token = existing_fiber_token
          return unless token && token.object_id == @owner_id

          @depth -= 1
          if @depth <= 0
            @depth = 0
            @owner_id = nil
            @owner_ref = nil
            @owner_thread = nil
            if @waiters > 0
              if provider.send(:closed_after_fork_check?) || disconnected?(connection)
                @available.broadcast
              else
                @available.signal
              end
            end
          end
        end
      end

      private

      # Callers must hold @mutex.
      def existing_fiber_token
        token = @fiber_tokens[Fiber.current]
        (token && token.thread.equal?(Thread.current)) ? token : nil
      end

      def fiber_token
        token = @fiber_tokens[Fiber.current]
        return token if token && token.thread.equal?(Thread.current)

        token = OwnerToken.new(Thread.current, nil)
        token.weak_ref = WeakRef.new(token)
        @fiber_tokens[Fiber.current] = token
      end

      def claim(token, token_id)
        if @owner_id && @owner_id == token_id
          @depth += 1
          return true
        end

        @owner_id = token_id
        @owner_ref = token.weak_ref
        @owner_thread = Thread.current
        @depth = 1
        true
      end

      def reap_abandoned_owner!(connection)
        return unless @owner_id && @owner_ref && !@owner_ref.weakref_alive?

        @owner_id = nil
        @owner_ref = nil
        @owner_thread = nil
        @depth = 0
        rollback_abandoned_vr_transaction!(connection)
        @available.broadcast if @waiters > 0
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
      Thread.handle_interrupt(INTERRUPT_NEVER) do
        @lock.acquire(@connection, self)
        acquired = true
        Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
          yield @connection
        end
      ensure
        @lock.release(@connection, self) if acquired
      end
    end

    def try_with_connection
      return nil if owned?

      acquired = false
      Thread.handle_interrupt(INTERRUPT_NEVER) do
        return nil unless @lock.try_acquire(@connection, self)

        acquired = true
        Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
          yield @connection
        end
      ensure
        @lock.release(@connection, self) if acquired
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

      @lock.held_by_current_fiber?(@connection, self)
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def closed_after_fork_check?
      reset_on_fork!
      @closed
    end

    def reset_on_fork!
      return if @pid == Process.pid

      @pid = Process.pid
      # A borrowed PG::Connection socket belongs to the parent process and must not be reused after fork.
      @closed = true
      @lock.reset_on_fork!
    end
  end
end
