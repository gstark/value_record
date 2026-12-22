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
require "value_record/value_freezer"

module ValueRecord
  class UnknownColumnError < ArgumentError
  end

  class Relation
    class PredicateBuilder
      def initialize(table, table_metadata, type_registry: Types.default_registry, attribute_types: nil)
        @table = table
        @attribute_types = attribute_types
        columns = {}
        attributes = {}
        nil_equalities = {}
        nil_inequalities = {}
        asc_orders = {}
        desc_orders = {}
        table_metadata.columns.each do |column|
          col_sym = column.name
          col_str = col_sym.name
          columns[col_sym] = column
          columns[col_str] = column
          attr = table[col_sym].freeze
          attributes[col_sym] = attr
          casted_nil = Arel::Nodes::Casted.new(nil, attr).freeze
          nil_eq = Arel::Nodes::Equality.new(attr, casted_nil).freeze
          nil_neq = Arel::Nodes::NotEqual.new(attr, casted_nil).freeze
          nil_equalities[col_sym] = nil_eq
          nil_equalities[col_str] = nil_eq
          nil_inequalities[col_sym] = nil_neq
          nil_inequalities[col_str] = nil_neq
          asc = Arel::Nodes::Ascending.new(attr).freeze
          desc = Arel::Nodes::Descending.new(attr).freeze
          asc_orders[col_sym] = asc
          asc_orders[col_str] = asc
          desc_orders[col_sym] = desc
          desc_orders[col_str] = desc
        end
        @columns = columns.freeze
        @attributes = attributes.freeze
        @nil_equalities = nil_equalities.freeze
        @nil_equality_lists = nil_equalities.transform_values { |node| [node].freeze }.freeze
        @nil_inequalities = nil_inequalities.freeze
        @asc_orders = asc_orders.freeze
        @asc_order_lists = asc_orders.transform_values { |node| [node].freeze }.freeze
        @desc_orders = desc_orders.freeze
        @type_registry = type_registry
        @codecs = {}
        @bool_equalities = {}
        @bool_equality_lists = {}
        if type_registry.respond_to?(:for_column)
          table_metadata.columns.each do |column|
            codec = begin
              Types.codec_for_model_column(nil, column, type_registry, attribute_types:)
            rescue Types::UnknownTypeError
              nil
            end
            if codec
              @codecs[column.name] = codec
              if codec.instance_of?(Types::BooleanCodec)
                attr = @attributes[column.name]
                t_eq = Arel::Nodes::Equality.new(attr, Arel::Nodes::BindParam.new(Arel::BindValue.new(name: column.name, value: true, type: codec)).freeze).freeze
                f_eq = Arel::Nodes::Equality.new(attr, Arel::Nodes::BindParam.new(Arel::BindValue.new(name: column.name, value: false, type: codec)).freeze).freeze
                @bool_equalities[column.name] = [f_eq, t_eq].freeze
                @bool_equality_lists[column.name] = [[f_eq].freeze, [t_eq].freeze].freeze
              end
            end
          end
        elsif type_registry.respond_to?(:resolve_or_nil)
          table_metadata.columns.each do |column|
            codec = attribute_types&.[](column.name) || type_registry.resolve_or_nil(type_name: column.type_name, oid: column.oid)
            @codecs[column.name] = codec if codec
          end
        end
        @codecs.freeze
        @bool_equalities.freeze
        @bool_equality_lists.freeze
        @basic_handler = BasicObjectHandler.new(self)
        @array_handler = ArrayHandler.new(self)
        @range_handler = RangeHandler.new(self)
        @relation_handler = RelationHandler.new
        @handlers = []
        @custom_handlers = false
        register_default_handlers
      end

      def custom_handlers?
        @custom_handlers
      end

      def register_handler(klass, handler)
        @custom_handlers = true
        @handlers.unshift([klass, handler])
      end

      def known_column?(key)
        @columns.key?(key)
      end

      def order_node_for(key, direction)
        (direction == :asc) ? @asc_orders[key] : @desc_orders[key]
      end

      def asc_order_list_for(key)
        @asc_order_lists[key]
      end

      def nil_inequality_for_key(key)
        @nil_inequalities[key]
      end

      def build_from_hash(attributes)
        if attributes.size == 1
          attributes.each do |key, value|
            column = column_for(key)
            if !@custom_handlers
              if value.nil?
                return @nil_equality_lists[column.name]
              elsif (value.equal?(true) || value.equal?(false)) && (pair = @bool_equality_lists[column.name])
                return value ? pair[1] : pair[0]
              end
            end
            return [build(@attributes[column.name], value)]
          end
        end

        seen = {}
        attributes.map do |key, value|
          column = column_for(key)
          raise ArgumentError, "Duplicate column #{column.name}" if seen[column.name]

          seen[column.name] = true
          if !@custom_handlers
            if value.nil?
              next @nil_equalities[column.name]
            elsif (value.equal?(true) || value.equal?(false)) && (pair = @bool_equalities[column.name])
              next value ? pair[1] : pair[0]
            end
          end
          build(@attributes[column.name], value)
        end
      end

      def build(attribute, value)
        handler_for(value).call(attribute, value)
      end

      def column_codec(column_name)
        column = column_for(column_name)
        @codecs.fetch(column.name) { @type_registry.for_column(column) }
      end

      def nil_equality_for(attribute)
        cached = @nil_equalities[attribute.name]
        return cached if cached && cached.left.equal?(attribute)

        Arel::Nodes::Equality.new(attribute, Arel::Nodes::Casted.new(nil, attribute).freeze).freeze
      end

      def build_bind_attribute(column_name, value)
        column = column_for(column_name)
        codec = @codecs.fetch(column.name) { @type_registry.for_column(column) }
        build_bind_attribute_with_codec(column.name, value, codec)
      end

      def build_bind_attribute_with_codec(column_name, value, codec)
        if Types.trusted_builtin_codec?(codec)
          cast = codec.cast(value, field: column_name)
          bind = Arel::BindValue.new(name: column_name, value: cast, type: codec)
          return Arel::Nodes::BindParam.new(bind).freeze
        end

        cast, bind_type = Types.prepare_bind(codec, value, field: column_name)
        frozen_cast = ValueFreezer.freeze_copy(cast)
        bind = Arel::BindValue.new(name: column_name, value: frozen_cast, type: bind_type)
        Arel::Nodes::BindParam.new(bind).freeze
      end

      private

      def cast_with_codec(codec, value, field)
        if codec.is_a?(Types::Codec) || codec_accepts_field_keyword?(codec)
          codec.cast(value, field:)
        else
          codec.cast(value)
        end
      end

      def codec_accepts_field_keyword?(codec)
        codec.method(:cast).parameters.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
        end
      end

      def register_default_handlers
        @handlers.unshift([BasicObject, @basic_handler])
        @handlers.unshift([Array, @array_handler])
        @handlers.unshift([Range, @range_handler])
        @handlers.unshift([Relation, @relation_handler])
      end

      def handler_for(value)
        unless @custom_handlers
          case value
          when Relation then return @relation_handler
          when Range then return @range_handler
          when Array then return @array_handler
          else return @basic_handler
          end
        end

        @handlers.find { |klass, _| klass === value }.last
      end

      def column_for(key)
        unless key.is_a?(Symbol) || key.is_a?(String)
          raise ArgumentError, "Column name must be a String or Symbol"
        end
        raise ArgumentError, "Column name cannot be empty" if key.empty?

        @columns.fetch(key) do
          raise UnknownColumnError, "Unknown column #{key.inspect} on #{@table.name}"
        end
      end
    end
  end
end
