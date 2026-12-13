# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/select_manager.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, removed Crud and global Table.engine fallback, and required explicit visitor in #where_sql.

require "value_record/arel/errors"
require "value_record/arel/nodes/select_statement"
require "value_record/arel/quoter"
require "value_record/arel/tree_manager"

module ValueRecord
  module Arel
    class SelectManager < TreeManager
      STRING_OR_SYMBOL_CLASS = [Symbol, String].freeze

      def initialize(table = nil)
        @ast = Nodes::SelectStatement.new(table)
        @ctx = @ast.cores.last
      end

      def initialize_copy(other)
        super
        @ctx = @ast.cores.last
      end

      def limit
        @ast.limit&.expr
      end
      alias_method :taken, :limit

      def constraints
        @ctx.wheres
      end

      def offset
        @ast.offset&.expr
      end

      def skip(amount)
        @ast.offset = amount ? Nodes::Offset.new(amount) : nil
        self
      end
      alias_method :offset=, :skip

      def exists
        Nodes::Exists.new(@ast)
      end

      def as(other)
        if other.is_a?(Nodes::SqlLiteral)
          return create_table_alias(create_grouping(@ast), other)
        end

        name = other.is_a?(Symbol) ? other.name : other.to_s
        alias_name = Quoter.unquoted_identifier?(name) ? Nodes::SqlLiteral.new(name, retryable: true) : name.dup
        create_table_alias(create_grouping(@ast), alias_name)
      end

      def lock(locking = Arel.sql("FOR UPDATE"))
        locking = case locking
        when true
          Arel.sql("FOR UPDATE")
        when Nodes::SqlLiteral
          locking
        when String
          Arel.sql(locking)
        else
          locking
        end

        @ast.lock = Nodes::Lock.new(locking)
        self
      end

      def locked
        @ast.lock
      end

      def on(*exprs)
        @ctx.source.right.last.right = Nodes::On.new(collapse(exprs))
        self
      end

      def group(*columns)
        columns.each do |column|
          column = case column
          when Nodes::SqlLiteral
            column
          when String
            Nodes::SqlLiteral.new(column)
          when Symbol
            Nodes::SqlLiteral.new(column.name)
          else
            column
          end

          @ctx.groups.push(Nodes::Group.new(column))
        end
        self
      end

      def from(table)
        table = Nodes::SqlLiteral.new(table) if table.is_a?(String)

        case table
        when Nodes::Join
          @ctx.source.right << table
        else
          @ctx.source.left = table
        end

        self
      end

      def froms
        @ast.cores.filter_map(&:from)
      end

      def join(relation, klass = Nodes::InnerJoin)
        return self unless relation

        case relation
        when String, Nodes::SqlLiteral
          raise EmptyJoinError if relation.empty?

          klass = Nodes::StringJoin
        end

        @ctx.source.right << create_join(relation, nil, klass)
        self
      end

      def outer_join(relation)
        join(relation, Nodes::OuterJoin)
      end

      def having(expr)
        @ctx.havings << expr
        self
      end

      def project(*projections)
        @ctx.projections.concat(
          projections.map do |x|
            STRING_OR_SYMBOL_CLASS.include?(x.class) ? Nodes::SqlLiteral.new(x.to_s) : x
          end
        )
        self
      end

      def projections
        @ctx.projections
      end

      def projections=(projections)
        @ctx.projections = projections
      end

      def distinct(value = true)
        @ctx.set_quantifier = value ? Nodes::Distinct.new : nil
        self
      end

      def distinct_on(value)
        @ctx.set_quantifier = value ? Nodes::DistinctOn.new(value) : nil
        self
      end

      def order(*expr)
        @ast.orders.concat(
          expr.map do |x|
            STRING_OR_SYMBOL_CLASS.include?(x.class) ? Nodes::SqlLiteral.new(x.to_s) : x
          end
        )
        self
      end

      def orders
        @ast.orders
      end

      def where(expr)
        expr = expr.ast if expr.is_a?(TreeManager)
        @ctx.wheres << expr
        self
      end

      def where_sql(visitor = nil)
        unless visitor.respond_to?(:accept)
          raise ArgumentError, "A visitor responding to #accept is required to compile SQL"
        end
        return if @ctx.wheres.empty?

        Nodes::SqlLiteral.new("WHERE #{Nodes::And.new(@ctx.wheres).to_sql(visitor)}")
      end

      def take(limit)
        @ast.limit = limit ? Nodes::Limit.new(limit) : nil
        self
      end
      alias_method :limit=, :take

      def join_sources
        @ctx.source.right
      end

      def source
        @ctx.source
      end

      private

      def collapse(exprs)
        exprs = exprs.compact.map do |expr|
          expr.is_a?(String) ? Arel.sql(expr) : expr
        end

        if exprs.length == 1
          exprs.first
        else
          create_and(exprs)
        end
      end
    end
  end
end
