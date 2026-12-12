# frozen_string_literal: true

require "value_record/arel/collectors/bind"
require "value_record/arel/collectors/composite"
require "value_record/arel/collectors/sql_string"
require "value_record/arel/quoter"
require "value_record/arel/tree_manager"
require "value_record/arel/visitors/postgresql"

module ValueRecord
  module Arel
    # Immutable compiled PostgreSQL statement with ordered positional bind values.
    CompiledQuery = Data.define(:sql, :binds) do
      def initialize(sql:, binds:)
        super(sql: sql.dup.freeze, binds: binds.dup.freeze)
      end
    end

    # Compiles ValueRecord::Arel ASTs and TreeManagers into PostgreSQL SQL and ordered binds.
    class Compiler
      def self.compile(ast_or_manager, quoter: Quoter.new)
        new(quoter: quoter).compile(ast_or_manager)
      end

      def self.compile_with_bind_values(ast_or_manager, quoter: Quoter.new)
        new(quoter: quoter).compile_with_bind_values(ast_or_manager)
      end

      def initialize(quoter: Quoter.new)
        @visitor = Visitors::PostgreSQL.new(quoter)
      end

      def compile(ast_or_manager)
        raw = compile_with_bind_values(ast_or_manager)
        unwrapped_binds = raw.binds.map { |bind| unwrap_bind(bind) }
        CompiledQuery.new(sql: raw.sql, binds: unwrapped_binds)
      end

      def compile_with_bind_values(ast_or_manager)
        node = ast_or_manager.is_a?(TreeManager) ? ast_or_manager.ast : ast_or_manager
        collector = Collectors::Composite.new(Collectors::SQLString.new, Collectors::Bind.new)
        sql, binds = @visitor.accept(node, collector).value
        CompiledQuery.new(sql: sql, binds: binds)
      end

      private

      def unwrap_bind(bind)
        if bind.respond_to?(:value_for_database)
          bind.value_for_database
        else
          bind
        end
      end
    end
  end
end
