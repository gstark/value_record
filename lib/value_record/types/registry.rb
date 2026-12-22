# frozen_string_literal: true

require "value_record/types/array_codec"
require "value_record/types/errors"

module ValueRecord
  module Types
    class Registry
      DYNAMIC_CACHE_LIMIT = 256
      BUILTIN_TYPE_NAMES = [
        "smallint", "int2", "integer", "int4", "bigint", "int8",
        "decimal", "numeric", "float", "float4", "real", "float8", "double precision",
        "text", "varchar", "character varying", "bpchar", "character", "char", '"char"', "name", "citext",
        "boolean", "bool", "date", "time", "time without time zone", "timestamptz", "timestamp with time zone",
        "timestamp", "timestamp without time zone", "uuid", "json", "jsonb"
      ].to_h { |name| [name, true] }.freeze
      private_constant :DYNAMIC_CACHE_LIMIT, :BUILTIN_TYPE_NAMES

      def initialize(codecs = {})
        raise ArgumentError, "Expected frozen codecs" unless codecs.values.all?(&:frozen?)

        @codecs = codecs.dup.freeze
        @dynamic_mutex = Mutex.new
        @dynamic_codecs = {}
        freeze
      end

      def register(codec:, type_name: codec.type_name, oid: nil)
        keys = Array(type_name).map(&:to_s) + Array(oid)
        self.class.new(@codecs.merge(keys.to_h { |key| [key, codec] }))
      end
      alias_method :with, :register

      def resolve_or_nil(key = nil, type_name: key, oid: nil)
        name = type_name.is_a?(Symbol) ? type_name.to_s : type_name
        @codecs[oid] || @codecs[name] || resolve_dynamic_array(name)
      end

      def resolve!(key = nil, type_name: key, oid: nil)
        if type_name.is_a?(Integer)
          oid = type_name
          type_name = nil
        end
        resolve_or_nil(type_name:, oid:) || raise(UnknownTypeError.new(type_name:, oid:))
      end

      def for_column(column)
        codec = resolve_declared_type(column) || resolve!(type_name: column.type_name, oid: column.oid)
        if codec.is_a?(ArrayCodec) && codec.json_element? && column.respond_to?(:dimensions) && column.dimensions > 1
          memoize_dynamic_codec([codec.object_id, column.dimensions]) { codec.with_dimensions(column.dimensions) }
        else
          codec
        end
      end

      private

      def resolve_declared_type(column)
        declared = if column.respond_to?(:base_sql_type) && column.base_sql_type
          column.base_sql_type
        elsif column.respond_to?(:sql_type)
          column.sql_type
        end
        return unless declared.is_a?(String) && !declared.empty?

        column_type = column.type_name.to_s
        if declared.end_with?("[]")
          element = declared.delete_suffix("[]")
          return if element.empty? || BUILTIN_TYPE_NAMES.key?(element) || "_#{element}" == column_type

          resolve_declared_array(element, declared)
        else
          return if BUILTIN_TYPE_NAMES.key?(declared) || declared == column_type

          resolve_declared_scalar(declared)
        end
      end

      def resolve_declared_scalar(declared)
        @codecs[declared] || begin
          unqualified = unqualified_type_name(declared)
          @codecs[unqualified] if unqualified && !BUILTIN_TYPE_NAMES.key?(unqualified)
        end
      end

      def resolve_declared_array(element, declared)
        @codecs[declared] || @codecs["_#{element}"] || resolve_dynamic_array("_#{element}") || begin
          unqualified = unqualified_type_name(element)
          return unless unqualified && !BUILTIN_TYPE_NAMES.key?(unqualified)

          @codecs["#{unqualified}[]"] || @codecs["_#{unqualified}"] || resolve_dynamic_array("_#{unqualified}")
        end
      end

      def unqualified_type_name(name)
        dot = name.rindex(".")
        return unless dot

        unqualified = name[(dot + 1)..]
        unqualified unless unqualified.empty?
      end

      def resolve_dynamic_array(name)
        return unless name.is_a?(String) && name.start_with?("_") && name.bytesize > 1

        element_codec = @codecs[name.delete_prefix("_")]
        return unless element_codec.is_a?(Codec) && !element_codec.is_a?(ArrayCodec)

        memoize_dynamic_codec(name) { ArrayCodec.new(element_codec:, type_name: name) }
      end

      def memoize_dynamic_codec(key)
        @dynamic_mutex.synchronize do
          cached = @dynamic_codecs[key]
          return cached if cached

          built = yield
          @dynamic_codecs.shift while @dynamic_codecs.size >= DYNAMIC_CACHE_LIMIT
          @dynamic_codecs[key.is_a?(String) ? -key : key] = built
        end
      end
    end
  end
end
