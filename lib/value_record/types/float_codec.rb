# frozen_string_literal: true

require "bigdecimal"
require "value_record/types/codec"

module ValueRecord
  module Types
    class FloatCodec < Codec
      MAX_STRING_BYTES = 256
      ZERO_DECIMAL_PATTERN = /\A[+-]?(?:0+(?:\.0*)?|\.0+)(?:[eE][+-]?\d+)?\z/
      SPECIAL_VALUES = {
        "Infinity" => Float::INFINITY,
        "+Infinity" => Float::INFINITY,
        "-Infinity" => -Float::INFINITY,
        "NaN" => Float::NAN
      }.freeze
      private_constant :MAX_STRING_BYTES, :ZERO_DECIMAL_PATTERN

      def cast(value, field: nil)
        return if value.nil?

        result = convert(value, field:)
        raise CastError.new(type_name:, field:) if result.nil?

        result.freeze
      rescue ArgumentError, EncodingError, ::RangeError
        # Parser exceptions can include the input in their messages.
        raise CastError.new(type_name:, field:), cause: nil
      end

      private

      def convert(value, field: nil)
        case value
        when Float
          value
        when Integer
          converted = value.to_f
          raise RangeError.new(type_name:, field:) unless converted.finite?

          converted
        when BigDecimal
          converted = value.to_f
          if value.finite? && (!converted.finite? || (!value.zero? && converted.zero?))
            raise RangeError.new(type_name:, field:)
          end

          converted
        when String
          return nil if value.bytesize > MAX_STRING_BYTES

          SPECIAL_VALUES.fetch(value) do
            if DECIMAL_PATTERN.match?(value)
              converted = Float(value)
              if !converted.finite? || (converted.zero? && !ZERO_DECIMAL_PATTERN.match?(value))
                raise RangeError.new(type_name:, field:)
              end

              converted
            end
          end
        end
      end
    end
  end
end
