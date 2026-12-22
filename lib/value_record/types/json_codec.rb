# frozen_string_literal: true

require "bigdecimal"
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
      MAX_DEPTH = 100
      DESERIALIZE_MAX_DEPTH = 512
      FIXED_POINT_EXPONENT_LIMIT = 100

      module DecimalParser
        def self.new(str)
          float = Float(str)
          decimal = BigDecimal(str)
          if float.finite? && BigDecimal(float.to_s) == decimal
            float
          else
            decimal.freeze
          end
        end
      end

      # An escaped NUL, but not the text of a backslash followed by u0000.
      ESCAPED_NUL = /(?<!\\)(?:\\\\)*\\u0000/
      private_constant :ESCAPED_NUL, :MAX_DEPTH, :DESERIALIZE_MAX_DEPTH, :FIXED_POINT_EXPONENT_LIMIT, :DecimalParser

      def initialize(type_name = :jsonb)
        super
      end

      def cast(value, field: nil, memo: nil)
        return nil if value.nil?
        return JSON_NULL if value.equal?(JSON_NULL)

        normalize_value(value, field:, visiting: {}.compare_by_identity, memo: memo || {}.compare_by_identity, depth: 0)
      end

      def serialize(value, field: nil)
        return nil if value.nil?
        return "null" if value.equal?(JSON_NULL)

        normalized = cast(value, field:)
        JSON.generate(prepare_json_value(normalized))
      rescue JSON::JSONError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def deserialize(value, field: nil)
        return nil if value.nil?
        return JSON_NULL if value.equal?(JSON_NULL)
        return cast(value, field:) unless value.is_a?(String)

        parsed = parse_json(value, field:)
        parsed.nil? ? JSON_NULL : parsed
      end

      private

      def parse_json(value, field:)
        text = value.encode(Encoding::UTF_8)
        raise CastError.new(type_name:, field:) unless text.valid_encoding?
        raise CastError.new(type_name:, field:) if type_name == :jsonb && ESCAPED_NUL.match?(text)

        JSON.parse(text, freeze: true, decimal_class: DecimalParser, max_nesting: DESERIALIZE_MAX_DEPTH, allow_duplicate_key: true)
      rescue JSON::JSONError, EncodingError, ArgumentError, ::RangeError
        # Parser exceptions can echo raw JSON payloads.
        raise CastError.new(type_name:, field:), cause: nil
      end

      def prepare_json_value(value)
        case value
        when BigDecimal
          JSON::Fragment.new(format_decimal(value))
        when Array
          copy = nil
          value.each_with_index do |item, index|
            prepared = prepare_json_value(item)
            next if prepared.equal?(item)

            copy ||= value.dup
            copy[index] = prepared
          end
          copy || value
        when Hash
          copy = nil
          value.each do |key, item|
            prepared = prepare_json_value(item)
            next if prepared.equal?(item)

            copy ||= value.dup
            copy[key] = prepared
          end
          copy || value
        else
          value
        end
      end

      def format_decimal(decimal)
        return decimal.to_s("F") if decimal.exponent.abs <= FIXED_POINT_EXPONENT_LIMIT

        # Avoid O(exponent) string allocation from BigDecimal#to_s("F") on extreme exponents.
        sign, digits, _base, exponent = decimal.split
        prefix = sign.negative? ? "-" : ""
        sci_exp = exponent - 1
        mantissa = (digits.bytesize == 1) ? digits : "#{digits.getbyte(0).chr}.#{digits.byteslice(1..)}"
        "#{prefix}#{mantissa}e#{sci_exp}"
      end

      def normalize_value(value, field:, visiting:, memo:, depth:, max_depth: MAX_DEPTH)
        case value
        when nil, true, false, Integer
          value
        when Float
          value.finite? ? value : raise(CastError.new(type_name:, field:))
        when BigDecimal
          raise CastError.new(type_name:, field:) unless value.finite?

          value.frozen? ? value : value.dup.freeze
        when String
          normalize_string(value, field:)
        when Array
          raise CastError.new(type_name:, field:) if depth >= max_depth

          visit(value, visiting, memo) do
            value.map { |item| normalize_value(item, field:, visiting:, memo:, depth: depth + 1, max_depth:) }.freeze
          end
        when Hash
          raise CastError.new(type_name:, field:) if depth >= max_depth

          normalize_hash(value, field:, visiting:, memo:, depth:, max_depth:)
        else
          # Inside a JSON container there is no SQL NULL vs JSON null distinction.
          return nil if value.equal?(JSON_NULL)

          raise CastError.new(type_name:, field:)
        end
      end

      def normalize_hash(hash, field:, visiting:, memo:, depth:, max_depth: MAX_DEPTH)
        visit(hash, visiting, memo) do
          normalized = {}
          hash.each do |raw_key, item|
            key = normalize_key(raw_key, field:)
            raise CastError.new(type_name:, field:) if normalized.key?(key)

            normalized[key] = normalize_value(item, field:, visiting:, memo:, depth: depth + 1, max_depth:)
          end
          normalized.freeze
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

        return text.freeze unless text.equal?(value)

        value.frozen? ? value : value.dup.freeze
      rescue EncodingError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def visit(value, visiting, memo)
        return memo[value] if memo.key?(value)
        if visiting.key?(value)
          raise CyclicValueError, "cyclic record value involving #{value.class}"
        end

        visiting[value] = true
        begin
          result = yield
        ensure
          visiting.delete(value)
        end
        memo[value] = result
      end
    end
  end
end
