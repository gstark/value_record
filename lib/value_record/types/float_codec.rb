# frozen_string_literal: true

require "bigdecimal"
require "value_record/types/codec"

module ValueRecord
  module Types
    class FloatCodec < Codec
      SPECIAL_VALUES = {"Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY, "NaN" => Float::NAN}.freeze

      def deserialize(value, field: nil)
        SPECIAL_VALUES.fetch(value) { super }
      end

      private

      def convert(value)
        case value
        when Float, Integer, BigDecimal then value.to_f
        when String then Float(value) if DECIMAL_PATTERN.match?(value)
        end
      end
    end
  end
end
