# frozen_string_literal: true

module ValueRecord
  class ConnectionPool
    def initialize(config, connector: nil)
      raise ConfigurationError, "Expected a ValueRecord::Config" unless config.is_a?(Config)

      @config = config
      @connector = connector || method(:connect)
      @mutex = Mutex.new
      @available = ConditionVariable.new
      @idle = []
      @owners = {}
      @closed = false
      @pid = Process.pid
    end

    def with_connection
      raise ArgumentError, "A block is required" unless block_given?

      owner = Fiber.current
      current = @mutex.synchronize do
        reset_on_fork!
        ensure_open!
        @owners[owner]
      end
      # Only the outer call owns the matching checkin.
      return yield current if current

      connection = nil
      reserved = false
      Thread.handle_interrupt(Object => :never) do
        # Reserve capacity before doing driver I/O outside the lock.
        connection = reserve(owner)
        reserved = true
        Thread.handle_interrupt(Object => :immediate) do
          if connection && !usable?(connection)
            discard(connection)
            connection = nil
          end
          connection ||= open_connection
          raise ConnectionError, "Connector returned no connection" unless connection

          @mutex.synchronize do
            reset_on_fork!
            ensure_open!
            @owners[owner] = connection
          end
          yield connection
        end
      ensure
        checkin(connection, owner) if reserved
      end
    end

    def closed?
      @mutex.synchronize { @closed }
    end

    def held_by_current_thread?
      @mutex.synchronize do
        reset_on_fork!
        !@owners[Fiber.current].nil?
      end
    end

    def close
      idle = @mutex.synchronize do
        reset_on_fork!
        @closed = true
        @available.broadcast
        @idle.shift(@idle.size)
      end
      idle.each { |connection| discard(connection) }
      nil
    end

    def size
      stats[:size]
    end

    def stats
      @mutex.synchronize do
        reset_on_fork!
        checked_out = @owners.count { |_, connection| connection }
        {size: @idle.size + checked_out, checked_out:,
         idle: @idle.size, pool_size: @config.pool_size}.freeze
      end
    end

    def inspect
      "#<#{self.class} config=#{@config.inspect} stats=#{stats.inspect}>"
    end
    alias_method :to_s, :inspect

    private

    def reset_on_fork!
      return if @pid == Process.pid

      # Never close inherited parent PG::Connection sockets in the child; drop references only.
      @pid = Process.pid
      @idle.clear
      @owners.clear
      @available = ConditionVariable.new
    end

    def reserve(owner)
      @mutex.synchronize do
        reset_on_fork!
        deadline = monotonic_time + @config.checkout_timeout
        loop do
          ensure_open!
          break if @owners.size < @config.pool_size

          remaining = deadline - monotonic_time
          raise ConnectionTimeoutError, "Connection checkout timed out" if remaining <= 0

          Thread.handle_interrupt(Object => :immediate) do
            @available.wait(@mutex, remaining)
          end
          reset_on_fork!
        end
        @owners[owner] = nil
        @idle.pop
      end
    end

    def checkin(connection, owner)
      reusable = false
      if connection
        Thread.handle_interrupt(Object => :immediate) do
          reusable = usable?(connection)
        rescue Exception # standard:disable Lint/RescueException
          reusable = false
        end
      end
      @mutex.synchronize do
        if @pid != Process.pid
          reset_on_fork!
          return
        end
        @owners.delete(owner)
        reusable = false if @closed
        @idle << connection if reusable
        @available.signal
      end
      discard(connection) if connection && !reusable
    end

    def ensure_open!
      raise ConnectionClosedError, "Connection pool is closed" if @closed
    end

    def connect(config)
      require "pg"
      PG.connect({client_encoding: "UTF8"}.merge(config.to_pg_params))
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
    rescue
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
