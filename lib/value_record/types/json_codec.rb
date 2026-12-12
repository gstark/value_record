# frozen_string_literal: true

require "json"
require "value_record/types/codec"
require "value_record/types/errors"
require "value_record/value_freezer"

module ValueRecord
  module Types
    class JsonNull
      def json_null?
        true
      end

      def nil?
        false
      end

      def inspect
        "ValueRecord::Types::JSON_NULL"
      end
      alias_method :to_s, :inspect
    end
    private_constant :JsonNull

    JSON_NULL = JsonNull.new.freeze

    class JsonCodec < Codec
      def initialize(type_name = :jsonb)
        super
      end

      def cast(value, field: nil)
        return nil if value.nil?
        return JSON_NULL if value.equal?(JSON_NULL)

        normalized = normalize_value(value, field:, visiting: {}.compare_by_identity)
        ValueFreezer.freeze_copy(normalized)
      end

      def serialize(value, field: nil)
        return nil if value.nil?
        return "null" if value.equal?(JSON_NULL)

        JSON.generate(cast(value, field:))
      rescue JSON::JSONError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def deserialize(value, field: nil)
        return nil if value.nil?
        return JSON_NULL if value.equal?(JSON_NULL)
        return cast(value, field:) unless value.is_a?(String)

        parsed = parse_json(value, field:)
        return JSON_NULL if parsed.nil?

        cast(parsed, field:)
      end

      private

      def parse_json(value, field:)
        text = value.encode(Encoding::UTF_8)
        raise CastError.new(type_name:, field:) unless text.valid_encoding?

        JSON.parse(text)
      rescue JSON::JSONError, EncodingError, ArgumentError
        # Parser exceptions can echo raw JSON payloads.
        raise CastError.new(type_name:, field:), cause: nil
      end

      def normalize_value(value, field:, visiting:)
        case value
        when nil, true, false, Integer
          value
        when Float
          value.finite? ? value : raise(CastError.new(type_name:, field:))
        when String
          normalize_string(value, field:)
        when Array
          visit(value, visiting) { value.map { |item| normalize_value(item, field:, visiting:) } }
        when Hash
          normalize_hash(value, field:, visiting:)
        else
          # Inside a JSON container there is no SQL NULL vs JSON null distinction.
          return nil if value.equal?(JSON_NULL)

          raise CastError.new(type_name:, field:)
        end
      end

      def normalize_hash(hash, field:, visiting:)
        visit(hash, visiting) do
          normalized = {}
          hash.each do |raw_key, item|
            key = normalize_key(raw_key, field:)
            raise CastError.new(type_name:, field:) if normalized.key?(key)

            normalized[key] = normalize_value(item, field:, visiting:)
          end
          normalized
        end
      end

      def normalize_key(key, field:)
        case key
        when String then normalize_string(key, field:)
        when Symbol then normalize_string(key.name, field:)
        else raise CastError.new(type_name:, field:)
        end
      end

      def normalize_string(value, field:)
        text = value.encode(Encoding::UTF_8)
        raise CastError.new(type_name:, field:) unless text.valid_encoding?
        # PostgreSQL jsonb rejects \u0000 in both keys and string values.
        raise CastError.new(type_name:, field:) if type_name == :jsonb && text.include?("\0")

        text
      rescue EncodingError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def visit(value, visiting)
        if visiting.key?(value)
          raise CyclicValueError, "cyclic record value involving #{value.class}"
        end

        visiting[value] = true
        begin
          yield
        ensure
          visiting.delete(value)
        end
      end
    end
  end
end
