# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/factory_methods.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and added create_or, create_not, and create_grouping helpers.

module ValueRecord
  module Arel
    module FactoryMethods
      def create_true
        Nodes::True.new
      end

      def create_false
        Nodes::False.new
      end

      def create_table_alias(relation, name)
        Nodes::TableAlias.new(relation, name)
      end

      def create_join(to, constraint = nil, klass = Nodes::InnerJoin)
        klass.new(to, constraint)
      end

      def create_string_join(to)
        create_join(to, nil, Nodes::StringJoin)
      end

      def create_and(clauses)
        Nodes::And.new(clauses)
      end

      def create_or(clauses)
        Nodes::Or.new(clauses)
      end

      def create_not(expr)
        Nodes::Not.new(expr)
      end

      def create_on(expr)
        Nodes::On.new(expr)
      end

      def create_grouping(expr)
        Nodes::Grouping.new(expr)
      end
      alias_method :grouping, :create_grouping

      def lower(column)
        Nodes::NamedFunction.new("LOWER", [Nodes.build_quoted(column)])
      end

      def coalesce(*exprs)
        Nodes::NamedFunction.new("COALESCE", exprs)
      end

      def cast(name, type)
        Nodes::NamedFunction.new("CAST", [name.as(type)])
      end
    end
  end
end
