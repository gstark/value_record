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
        frozen_sql = sql.frozen? ? sql : sql.dup.freeze
        frozen_binds = binds.frozen? ? binds : binds.dup.freeze
        super(sql: frozen_sql, binds: frozen_binds)
      end

      def inspect
        "#<#{self.class} sql=#{sql.inspect} bind_count=#{binds.length}>"
      end
      alias_method :to_s, :inspect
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
        sql, raw_binds = accept_ast(ast_or_manager)
        unwrapped_binds = raw_binds.map { |bind| unwrap_bind(bind) }.freeze
        CompiledQuery.new(sql: sql.freeze, binds: unwrapped_binds)
      end

      def compile_with_bind_values(ast_or_manager)
        sql, raw_binds = accept_ast(ast_or_manager)
        CompiledQuery.new(sql: sql.freeze, binds: raw_binds.freeze)
      end

      private

      def accept_ast(ast_or_manager)
        node = ast_or_manager.is_a?(TreeManager) ? ast_or_manager.ast : ast_or_manager
        collector = Collectors::Composite.new(Collectors::SQLString.new, Collectors::Bind.new)
        @visitor.accept(node, collector).value
      end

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
