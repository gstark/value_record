# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/table.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and removed implicit global Table.engine accessor.

require "value_record/arel/alias_predication"
require "value_record/arel/attributes/attribute"
require "value_record/arel/errors"
require "value_record/arel/factory_methods"

module ValueRecord
  module Arel
    class Table
      include AliasPredication
      include FactoryMethods

      attr_accessor :name
      attr_reader :table_alias, :type_caster

      def initialize(name, as: nil, type_caster: nil)
        name = name.name if name.is_a?(Symbol)
        as = as.name if as.is_a?(Symbol)

        # Arel builders can edit their own name until the table is frozen.
        @name = (name.is_a?(String) && !name.frozen?) ? name.dup : name
        @type_caster = type_caster
        as = -as if as.is_a?(String)
        @table_alias = (as.to_s == @name) ? nil : as
      end

      def freeze
        @name = -@name if @name.is_a?(String) && !@name.frozen?
        super
      end

      def alias(name = "#{self.name}_2")
        Nodes::TableAlias.new(self, name)
      end

      def from
        SelectManager.new(self)
      end

      def join(relation, klass = Nodes::InnerJoin)
        return from unless relation

        case relation
        when String, Nodes::SqlLiteral
          raise EmptyJoinError if relation.empty?

          klass = Nodes::StringJoin
        end

        from.join(relation, klass)
      end

      def outer_join(relation)
        join(relation, Nodes::OuterJoin)
      end

      def group(*columns)
        from.group(*columns)
      end

      def order(*expr)
        from.order(*expr)
      end

      def where(condition)
        from.where(condition)
      end

      def project(*things)
        from.project(*things)
      end

      def take(amount)
        from.take(amount)
      end

      def skip(amount)
        from.skip(amount)
      end

      def having(expr)
        from.having(expr)
      end

      def [](name, table = self)
        name = name.name if name.is_a?(Symbol)
        Attributes::Attribute.new(table, name)
      end

      def hash
        # Exclude table_alias so table hashes stay stable across cyclic alias references.
        [@name, @type_caster].hash
      end

      def eql?(other)
        self.class == other.class &&
          @name == other.name &&
          @table_alias == other.table_alias &&
          @type_caster.eql?(other.type_caster)
      end
      alias_method :==, :eql?

      def type_cast_for_database(attr_name, value)
        type_caster.type_cast_for_database(attr_name, value)
      end

      def type_for_attribute(name)
        type_caster.type_for_attribute(name)
      end

      def able_to_type_cast?
        !type_caster.nil?
      end
    end
  end
end
