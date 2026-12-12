# frozen_string_literal: true

module ValueRecord
  class ConnectionProvider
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
      @depth = 0
      @closed = false
      @mutex = Mutex.new
      @available = ConditionVariable.new
    end

    def owned?
      !@pool.nil?
    end

    def with_connection(&block)
      return @pool.with_connection(&block) if owned?
      raise ArgumentError, "A block is required" unless block

      acquired = false
      Thread.handle_interrupt(Object => :never) do
        acquire
        acquired = true
        Thread.handle_interrupt(Object => :immediate) do
          yield @connection
        end
      ensure
        release if acquired
      end
    end

    def close
      return @pool.close if owned?

      @mutex.synchronize do
        @closed = true
        @available.broadcast
      end
      nil
    end

    def closed?
      owned? ? @pool.closed? : @mutex.synchronize { @closed }
    end

    def held_by_current_thread?
      owned? ? @pool.held_by_current_thread? : @mutex.synchronize { @owner == Fiber.current }
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def acquire
      owner = Fiber.current
      @mutex.synchronize do
        while @owner && @owner != owner && !@closed && !disconnected?
          Thread.handle_interrupt(Object => :immediate) do
            @available.wait(@mutex)
          end
        end
        if @closed || disconnected?
          @available.broadcast
          raise ConnectionClosedError, "Borrowed connection is closed"
        end

        @owner = owner
        @depth += 1
      end
    end

    def release
      @mutex.synchronize do
        @depth -= 1
        if @depth.zero?
          @owner = nil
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
