# frozen_string_literal: true

require "bigdecimal"
require "value_record/types/codec"

module ValueRecord
  module Types
    class DecimalCodec < Codec
      private

      def convert(value)
        decimal = case value
        when BigDecimal then value
        when Integer then BigDecimal(value)
        when Float then BigDecimal(value.to_s) if value.finite?
        when Rational then exact_decimal(value)
        when String then BigDecimal(value) if DECIMAL_PATTERN.match?(value)
        end

        # Bound fixed-point expansion to PostgreSQL's unconstrained numeric limits.
        decimal if decimal&.finite? && decimal.exponent <= 131_072 && decimal.scale <= 16_383
      end

      def exact_decimal(value)
        # A terminating fraction needs at most one decimal place per denominator bit.
        precision = value.numerator.abs.to_s.size + value.denominator.bit_length
        decimal = BigDecimal(value, precision)
        decimal if decimal.to_r == value
      end

      def encode(value)
        value.to_s("F")
      end
    end
  end
end
