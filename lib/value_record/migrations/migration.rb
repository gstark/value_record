# frozen_string_literal: true

module ValueRecord
  module Migrations
    class Migration
      @ddl_transaction = true
      @baseline = false

      class << self
        def disable_ddl_transaction!
          @ddl_transaction = false
        end

        def ddl_transaction?
          defined?(@ddl_transaction) ? @ddl_transaction : superclass.ddl_transaction?
        end

        def baseline!
          @baseline = true
        end

        def baseline?
          defined?(@baseline) ? @baseline : superclass.baseline?
        end
      end

      attr_reader :connection

      def initialize(connection)
        @connection = connection
      end

      def adapter
        @connection.adapter
      end

      def raw_connection
        @connection.raw_connection
      end

      def execute(sql, binds = [])
        @connection.execute(sql, binds)
      end

      def quote_ident(name)
        @connection.quote_ident(name)
      end

      def quote_literal(value)
        @connection.quote_literal(value)
      end

      def up
        raise NotImplementedError, "#{self.class} must implement #up"
      end

      def down
        raise IrreversibleMigrationError, "#{self.class} does not implement #down"
      end
    end
  end
end
