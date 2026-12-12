# frozen_string_literal: true

require "bigdecimal"
require "value_record/types/codec"

module ValueRecord
  module Types
    class FloatCodec < Codec
      SPECIAL_VALUES = {
        "Infinity" => Float::INFINITY,
        "+Infinity" => Float::INFINITY,
        "-Infinity" => -Float::INFINITY,
        "NaN" => Float::NAN
      }.freeze

      private

      def convert(value)
        case value
        when Float
          value
        when Integer
          converted = value.to_f
          converted.finite? ? converted : nil
        when BigDecimal
          converted = value.to_f
          (value.finite? && !converted.finite?) ? nil : converted
        when String
          SPECIAL_VALUES.fetch(value) do
            if DECIMAL_PATTERN.match?(value)
              converted = Float(value)
              converted.finite? ? converted : nil
            end
          end
        end
      end
    end
  end
end
