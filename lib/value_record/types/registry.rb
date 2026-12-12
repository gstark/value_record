# frozen_string_literal: true

require "value_record/types/array_codec"
require "value_record/types/errors"

module ValueRecord
  module Types
    class Registry
      DYNAMIC_CACHE_LIMIT = 256
      private_constant :DYNAMIC_CACHE_LIMIT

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
        codec = resolve!(type_name: column.type_name, oid: column.oid)
        if codec.is_a?(ArrayCodec) && codec.json_element? && column.respond_to?(:dimensions) && column.dimensions > 1
          memoize_dynamic_codec([codec.object_id, column.dimensions]) { codec.with_dimensions(column.dimensions) }
        else
          codec
        end
      end

      private

      def resolve_dynamic_array(name)
        return unless name.is_a?(String) && name.start_with?("_") && name.bytesize > 1

        element_codec = @codecs[name.delete_prefix("_")]
        return unless element_codec && !element_codec.is_a?(ArrayCodec)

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
