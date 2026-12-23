# frozen_string_literal: true

module ValueRecord
  module Migrations
    class Connection
      attr_reader :adapter, :raw_connection

      def initialize(adapter, raw_connection)
        @adapter = adapter
        @raw_connection = raw_connection
      end

      # With binds, returns a ValueRecord::Result. Without binds, runs any number
      # of statements and returns nil.
      def execute(sql, binds = [])
        return adapter.execute(sql, binds) unless binds.empty?

        execute_script(sql)
      end

      def quote_ident(name)
        adapter.quote_ident(name)
      end

      def quote_literal(value)
        value.nil? ? "NULL" : raw_connection.escape_literal(value.to_s)
      end

      private

      # The extended protocol that the adapter uses rejects more than one statement.
      def execute_script(sql)
        result = raw_connection.exec(sql)
        adapter.mark_search_path_dirty!(raw_connection) if Adapter::SEARCH_PATH_SQL_PATTERN.match?(sql)
        nil
      rescue PG::Error => error
        # Migration authors need the PostgreSQL message, which the adapter hides from application errors.
        raise StatementError.new(
          error.message,
          sqlstate: error.result&.error_field(PG::PG_DIAG_SQLSTATE),
          constraint_name: error.result&.error_field(PG::PG_DIAG_CONSTRAINT_NAME)
        )
      ensure
        result&.clear
      end
    end
  end
end
