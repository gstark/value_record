# frozen_string_literal: true

require "weakref"

module ValueRecord
  class ConnectionPool
    OwnerToken = Struct.new(:thread)
    private_constant :OwnerToken

    def initialize(config, connector: nil)
      raise ConfigurationError, "Expected a ValueRecord::Config" unless config.is_a?(Config)

      @config = config
      @connector = connector || method(:connect)
      @mutex = Mutex.new
      @available = ConditionVariable.new
      @idle = []
      @owners = {}
      @owner_refs = {}
      # Fiber[] storage is copied into child Fibers, so ownership is keyed by the Fiber itself.
      @fiber_owners = ObjectSpace::WeakKeyMap.new
      @closed = false
      @pid = Process.pid
    end

    def with_connection
      raise ArgumentError, "A block is required" unless block_given?

      existing_token = current_owner_token
      current = if existing_token
        @mutex.synchronize do
          reset_on_fork!
          ensure_open!
          @owners[existing_token.object_id]
        end
      else
        @mutex.synchronize do
          reset_on_fork!
          ensure_open!
          nil
        end
      end
      # Only the outer call owns the matching checkin.
      return yield current if current

      owner_token = OwnerToken.new(Thread.current)
      owner_id = owner_token.object_id
      checkout_pid = Process.pid
      connection = nil
      reserved = false
      Thread.handle_interrupt(Object => :never) do
        # Reserve capacity before doing driver I/O outside the lock.
        connection = reserve(owner_id, owner_token)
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
            @owners[owner_id] = connection
          end
          yield connection
        end
      ensure
        forget_owner_token(checkout_pid) if reserved
        checkin(connection, owner_id, checkout_pid) if reserved
      end
    end

    def closed?
      @mutex.synchronize { @closed }
    end

    def held_by_current_thread?
      token = current_owner_token
      return false unless token

      @mutex.synchronize do
        reset_on_fork!
        !@owners[token.object_id].nil?
      end
    end

    def close
      to_discard = @mutex.synchronize do
        reset_on_fork!
        abandoned = collect_abandoned_connections!
        @closed = true
        @available.broadcast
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

    def current_owner_token
      token = @mutex.synchronize do
        reset_on_fork!
        @fiber_owners[Fiber.current]
      end
      (token && token.thread.equal?(Thread.current)) ? token : nil
    end

    def forget_owner_token(checkout_pid)
      @mutex.synchronize do
        @fiber_owners.delete(Fiber.current) if checkout_pid == Process.pid && @pid == Process.pid
      end
    end

    # Without a scheduler, a Fiber blocked here also blocks every Fiber that could check a connection back in.
    def held_by_sibling_fibers?
      return false unless Fiber.scheduler.nil?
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
      @owner_refs.delete_if do |owner_id, ref|
        next false if ref.weakref_alive?

        conn = @owners.delete(owner_id)
        abandoned << conn if conn
        true
      end
      @available.broadcast unless abandoned.empty?
      abandoned
    end

    def reset_on_fork!
      return if @pid == Process.pid

      # Never close inherited parent PG::Connection sockets in the child; drop references only.
      @pid = Process.pid
      @idle.clear
      @owners.clear
      @owner_refs.clear
      @fiber_owners = ObjectSpace::WeakKeyMap.new
      @available = ConditionVariable.new
    end

    def reserve(owner_id, owner_token)
      abandoned = []
      begin
        @mutex.synchronize do
          reset_on_fork!
          abandoned.concat(collect_abandoned_connections!)
          deadline = monotonic_time + @config.checkout_timeout
          loop do
            ensure_open!
            break if @owners.size < @config.pool_size

            abandoned.concat(collect_abandoned_connections!)
            break if @owners.size < @config.pool_size
            if held_by_sibling_fibers?
              raise ConnectionError, "All pooled connections are held by other Fibers on the current thread"
            end

            remaining = deadline - monotonic_time
            raise ConnectionTimeoutError, "Connection checkout timed out" if remaining <= 0

            Thread.handle_interrupt(Object => :immediate) do
              @available.wait(@mutex, [remaining, 0.05].min)
            end
            reset_on_fork!
          end
          @owners[owner_id] = nil
          @owner_refs[owner_id] = WeakRef.new(owner_token)
          @fiber_owners[Fiber.current] = owner_token
          @idle.pop
        end
      ensure
        abandoned.each { |conn| discard(conn) }
      end
    end

    def checkin(connection, owner_id, checkout_pid = @pid)
      if checkout_pid != Process.pid
        @mutex.synchronize { reset_on_fork! }
        return
      end

      reusable = false
      if connection
        Thread.handle_interrupt(Object => :immediate) do
          reusable = usable?(connection)
        rescue Exception # standard:disable Lint/RescueException
          reusable = false
        end
      end
      @mutex.synchronize do
        if @pid != Process.pid || checkout_pid != Process.pid
          reset_on_fork!
          return
        end
        @owners.delete(owner_id)
        @owner_refs.delete(owner_id)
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
