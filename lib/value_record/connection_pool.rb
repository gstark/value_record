# frozen_string_literal: true

require "weakref"

module ValueRecord
  class ConnectionPool
    OwnerToken = Struct.new(:thread, :weak_ref)
    INTERRUPT_NEVER = {Object => :never}.freeze
    INTERRUPT_IMMEDIATE = {Object => :immediate}.freeze
    private_constant :OwnerToken, :INTERRUPT_NEVER, :INTERRUPT_IMMEDIATE

    def initialize(config, connector: nil)
      raise ConfigurationError, "Expected a ValueRecord::Config" unless config.is_a?(Config)

      @config = config
      @connector = connector || method(:connect)
      @mutex = Mutex.new
      @waiters = []
      @idle = []
      @owners = {}
      @owner_refs = {}
      # Fiber[] storage is copied into child Fibers, so ownership is keyed by the Fiber itself.
      @fiber_tokens = ObjectSpace::WeakKeyMap.new
      @closed = false
      @pid = Process.pid
    end

    def with_connection
      raise ArgumentError, "A block is required" unless block_given?

      checkout_pid = Process.pid
      reentrant = false
      owner_id = nil
      connection = nil
      reserved = false

      Thread.handle_interrupt(INTERRUPT_NEVER) do
        reentrant, owner_id, connection = acquire_or_reserve
        return Thread.handle_interrupt(INTERRUPT_IMMEDIATE) { yield connection } if reentrant

        reserved = true
        Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
          need_store = connection.nil?
          if connection && !usable?(connection)
            discard(connection)
            connection = nil
            need_store = true
          end
          if need_store
            connection = open_connection
            raise ConnectionError, "Connector returned no connection" unless connection

            @mutex.synchronize do
              reset_on_fork!
              ensure_open!
              @owners[owner_id] = connection
            end
          end
          yield connection
        end
      ensure
        checkin(connection, owner_id, checkout_pid) if reserved
      end
    end

    def closed?
      @mutex.synchronize { @closed }
    end

    def held_by_current_thread?
      @mutex.synchronize do
        reset_on_fork!
        token = existing_fiber_token
        !token.nil? && !@owners[token.object_id].nil?
      end
    end

    def close
      to_discard = @mutex.synchronize do
        reset_on_fork!
        abandoned = collect_abandoned_connections!
        @closed = true
        @waiters.each(&:signal)
        @idle.shift(@idle.size) + abandoned
      end
      to_discard.each { |connection| discard(connection) }
      nil
    end

    def size
      stats[:size]
    end

    def stats
      abandoned = nil
      result = @mutex.synchronize do
        reset_on_fork!
        abandoned = collect_abandoned_connections!
        checked_out = @owners.count { |_, connection| connection }
        {size: @idle.size + checked_out, checked_out:,
         idle: @idle.size, pool_size: @config.pool_size}.freeze
      end
      abandoned&.each { |connection| discard(connection) }
      result
    end

    def inspect
      "#<#{self.class} config=#{@config.inspect} stats=#{stats.inspect}>"
    end
    alias_method :to_s, :inspect

    private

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

    # Without a scheduler, a Fiber blocked here also blocks every Fiber that could check a connection back in.
    def held_by_sibling_fibers?
      return false unless Fiber.scheduler.nil?
      return false if @owners.size < @config.pool_size
      return false unless @owner_refs.size == @owners.size

      @owner_refs.each_value.all? do |ref|
        ref.__getobj__.thread.equal?(Thread.current)
      rescue WeakRef::RefError
        false
      end
    end

    def collect_abandoned_connections!
      return [] if @owner_refs.empty?

      abandoned = []
      reaped = false
      @owner_refs.delete_if do |owner_id, ref|
        next false if ref.weakref_alive?

        reaped = true
        conn = @owners.delete(owner_id)
        abandoned << conn if conn
        true
      end
      signal_next_waiter! if reaped
      abandoned
    end

    def can_acquire?(waiter)
      return false unless @owners.size < @config.pool_size

      @waiters.empty? || @waiters.first.equal?(waiter)
    end

    def signal_next_waiter!
      @waiters.first&.signal if @owners.size < @config.pool_size
    end

    def reset_on_fork!
      return if @pid == Process.pid

      # Never close inherited parent PG::Connection sockets in the child; drop references only.
      @pid = Process.pid
      @idle.clear
      @owners.clear
      @owner_refs.clear
      @fiber_tokens = ObjectSpace::WeakKeyMap.new
      @waiters.clear
    end

    def acquire_or_reserve
      abandoned = nil
      begin
        @mutex.synchronize do
          reset_on_fork!
          ensure_open!
          token = fiber_token
          owner_id = token.object_id
          if (current = @owners[owner_id])
            return [true, owner_id, current]
          end

          unless @owner_refs.empty?
            found = collect_abandoned_connections!
            abandoned = found unless found.empty?
          end
          deadline = nil
          waiter = nil
          begin
            loop do
              ensure_open!
              break if can_acquire?(waiter)

              unless @owner_refs.empty?
                found = collect_abandoned_connections!
                (abandoned ||= []).concat(found) unless found.empty?
              end
              break if can_acquire?(waiter)
              if held_by_sibling_fibers?
                raise ConnectionError, "All pooled connections are held by other Fibers on the current thread"
              end

              deadline ||= monotonic_time + @config.checkout_timeout
              remaining = deadline - monotonic_time
              raise ConnectionTimeoutError, "Connection checkout timed out" if remaining <= 0

              unless waiter
                waiter = ConditionVariable.new
                @waiters << waiter
              end
              Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
                waiter.wait(@mutex, [remaining, 0.05].min)
              end
              reset_on_fork!
            end
            @waiters.shift if waiter && @waiters.first.equal?(waiter)
            waiter = nil
            conn = @idle.pop
            @owners[owner_id] = conn
            @owner_refs[owner_id] = token.weak_ref
            signal_next_waiter!
            [false, owner_id, conn]
          ensure
            if waiter
              @waiters.delete(waiter)
              signal_next_waiter!
            end
          end
        end
      ensure
        abandoned&.each { |conn| discard(conn) }
      end
    end

    def checkin(connection, owner_id, checkout_pid = @pid)
      Thread.handle_interrupt(INTERRUPT_NEVER) do
        if checkout_pid != Process.pid
          @mutex.synchronize { reset_on_fork! }
          return
        end

        reusable = false
        returned_to_idle = false
        completed_check = false
        forked = false
        begin
          if connection
            Thread.handle_interrupt(INTERRUPT_IMMEDIATE) do
              reusable = usable?(connection)
            rescue IOError, SystemCallError
              reusable = false
            rescue => error
              raise unless defined?(::PG::Error) && error.is_a?(::PG::Error)

              reusable = false
            end
          end
          completed_check = true
        ensure
          reusable = false unless completed_check
          @mutex.synchronize do
            if @pid != Process.pid || checkout_pid != Process.pid
              reset_on_fork!
              forked = true
            else
              @owners.delete(owner_id)
              @owner_refs.delete(owner_id)
              reusable = false if @closed
              if reusable && connection
                @idle << connection
                returned_to_idle = true
              end
              signal_next_waiter!
            end
          end
          discard(connection) if !forked && connection && !returned_to_idle
        end
      end
    end

    def ensure_open!
      raise ConnectionClosedError, "Connection pool is closed" if @closed
    end

    def connect(config)
      require "pg"
      connection = PG.connect({client_encoding: "UTF8"}.merge(config.to_pg_params))
      connection.exec("SET datestyle = 'ISO'")&.clear
      connection
    rescue
      discard(connection) if connection
      raise
    end

    def open_connection
      @connector.call(@config)
    rescue
      raise ConnectionError, "Could not open PostgreSQL connection", cause: nil
    end

    def usable?(connection)
      return false if connection.respond_to?(:finished?) && connection.finished?
      return false if connection.respond_to?(:closed?) && connection.closed?
      return false if connection.respond_to?(:alive?) && !connection.alive?
      if defined?(PG::PQTRANS_IDLE) && connection.respond_to?(:transaction_status)
        return false unless connection.transaction_status == PG::PQTRANS_IDLE
      end
      if defined?(PG::CONNECTION_OK) && connection.respond_to?(:status)
        return false unless connection.status == PG::CONNECTION_OK
      end
      if defined?(PG::Connection) && connection.is_a?(PG::Connection) && pending_input?(connection)
        return verify_pg_connection(connection)
      end

      true
    rescue IOError, SystemCallError
      false
    rescue => error
      raise unless defined?(::PG::Error) && error.is_a?(::PG::Error)

      false
    end

    def pending_input?(connection)
      io = connection.socket_io
      !(io.respond_to?(:wait_readable) ? io.wait_readable(0) : IO.select([io], nil, nil, 0)).nil?
    end

    def verify_pg_connection(connection)
      result = connection.exec("")
      connection.status == PG::CONNECTION_OK && connection.transaction_status == PG::PQTRANS_IDLE
    ensure
      result&.clear
    end

    def discard(connection)
      connection.close unless connection.respond_to?(:finished?) && connection.finished?
    rescue
      # A failed close must not hide the original error.
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
