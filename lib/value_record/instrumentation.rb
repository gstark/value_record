# frozen_string_literal: true

module ValueRecord
  QueryEvent = Data.define(:category, :sql, :bind_count, :duration_ms, :affected_rows,
    :schema, :error_class, :sqlstate, :constraint_name) do
    def failed?
      !error_class.nil?
    end

    def succeeded?
      error_class.nil?
    end

    def schema?
      schema
    end

    def application?
      !schema && category != :transaction
    end
  end

  module Instrumentation
    Capture = Data.define(:result, :events) do
      def count
        events.size
      end

      def application_events
        events.select(&:application?).freeze
      end

      def schema_events
        events.select(&:schema?).freeze
      end

      def transaction_events
        events.select { |event| event.category == :transaction }.freeze
      end
    end

    class Bus
      def initialize
        @mutex = Mutex.new
        @subscribers = {}.freeze
      end

      def subscribe(subscriber = nil, &block)
        subscriber ||= block
        raise ArgumentError, "Expected a callable subscriber" unless subscriber.respond_to?(:call)

        token = Object.new.freeze
        @mutex.synchronize { @subscribers = @subscribers.merge(token => subscriber).freeze }
        token
      end

      def unsubscribe(token)
        @mutex.synchronize { @subscribers = @subscribers.except(token).freeze }
        nil
      end

      def has_subscribers?
        !@subscribers.empty?
      end

      def emit(event)
        # Callbacks can subscribe or unsubscribe without changing this snapshot.
        @subscribers.each_value do |subscriber|
          subscriber.call(event)
        rescue
          # An observer must never replace a query result or its exception.
          nil
        end
        nil
      end

      def instrument(sql, bind_count, category)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        completed = false
        result = yield
        completed = true
        result
      ensure
        duration_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        # A successful ROLLBACK can run while the original exception is still active.
        error = $! unless completed
        emit_query_event(sql, bind_count, category, duration_ms, result&.affected_rows, error)
      end

      def instrument_raw(sql, bind_count, category)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        completed = false
        affected_rows = nil
        value = yield(->(count) { affected_rows = count })
        completed = true
        value
      ensure
        duration_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
        error = $! unless completed
        emit_query_event(sql, bind_count, category, duration_ms, affected_rows, error)
      end

      def record_event(sql, bind_count, category, duration_ms, affected_rows, error = nil)
        emit_query_event(sql, bind_count, category, duration_ms, affected_rows, error)
      end

      private

      def emit_query_event(sql, bind_count, category, duration_ms, affected_rows, error)
        statement_error = error if error.is_a?(StatementError)
        # Strip caller metadata, including instance variables on frozen strings.
        sql = sql.is_a?(String) ? String.new(sql).freeze : ""
        category = category_for(sql, category)
        emit(QueryEvent.new(
          category:, sql:, bind_count:, duration_ms:, affected_rows:,
          schema: category == :schema, error_class: error_class_name(error),
          sqlstate: statement_error&.sqlstate&.dup&.freeze,
          constraint_name: statement_error&.constraint_name&.dup&.freeze
        ))
      end

      def error_class_name(error)
        return nil unless error

        name = error.class.name || error.class.inspect
        (name.is_a?(String) && !name.empty?) ? String.new(name).freeze : "Exception"
      end

      def category_for(sql, category)
        return category if %i[select insert update delete transaction schema].include?(category)
        return :other if category

        # Byte matching also works when the server rejected invalid text.
        case sql.b[/\A\s*([a-z]+)\b/i, 1]&.upcase
        when "SELECT", "WITH" then :select
        when "INSERT" then :insert
        when "UPDATE" then :update
        when "DELETE" then :delete
        when "BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE" then :transaction
        else :other
        end
      end
    end
  end
end
