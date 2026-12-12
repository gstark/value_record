# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Scoped to ValueRecord::Relation and replaced model and association lookups with explicit PostgreSQL metadata and codecs.

require "value_record/arel"
require "value_record/relation/predicate_builder/array_handler"
require "value_record/relation/predicate_builder/basic_object_handler"
require "value_record/relation/predicate_builder/range_handler"
require "value_record/relation/predicate_builder/relation_handler"
require "value_record/types"

module ValueRecord
  class UnknownColumnError < ArgumentError
  end

  class Relation
    class PredicateBuilder
      def initialize(table, table_metadata, type_registry: Types.default_registry)
        @table = table
        @columns = table_metadata.columns.to_h { |column| [column.name.to_s, column] }.freeze
        @type_registry = type_registry
        @handlers = []
        register_handler(BasicObject, BasicObjectHandler.new(self))
        register_handler(Array, ArrayHandler.new(self))
        register_handler(Range, RangeHandler.new(self))
        register_handler(Relation, RelationHandler.new)
      end

      def register_handler(klass, handler)
        @handlers.unshift([klass, handler])
      end

      def build_from_hash(attributes)
        seen = {}
        attributes.map do |key, value|
          column = column_for(key)
          raise ArgumentError, "Duplicate column #{column.name}" if seen[column.name]

          seen[column.name] = true
          build(@table[column.name], value)
        end
      end

      def build(attribute, value)
        handler_for(value).call(attribute, value)
      end

      def column_codec(column_name)
        @type_registry.for_column(column_for(column_name))
      end

      def build_bind_attribute(column_name, value)
        column = column_for(column_name)
        codec = @type_registry.for_column(column)
        cast = codec.cast(value, field: column.name)
        bind = Arel::BindValue.new(name: column.name, value: cast, type: codec)
        Arel::Nodes::BindParam.new(bind)
      end

      private

      def handler_for(value)
        @handlers.find { |klass, _| klass === value }.last
      end

      def column_for(key)
        unless key.is_a?(String) || key.is_a?(Symbol)
          raise ArgumentError, "Column name must be a String or Symbol"
        end
        raise ArgumentError, "Column name cannot be empty" if key.empty?

        @columns.fetch(key.to_s) do
          raise UnknownColumnError, "Unknown column #{key.inspect} on #{@table.name}"
        end
      end
    end
  end
end
