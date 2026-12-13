# frozen_string_literal: true

require "bigdecimal"
require "value_record/types/codec"

module ValueRecord
  module Types
    class DecimalCodec < Codec
      MAX_EXPONENT = 131_072
      MAX_SCALE = 16_383
      MAX_STRING_BYTES = 150_000
      MAX_NUMERATOR_BITS = 440_000
      MAX_DENOMINATOR_BITS = 55_000
      DECODED_NAN = BigDecimal("NaN").freeze
      DECODED_INFINITY = BigDecimal("Infinity").freeze
      DECODED_NEG_INFINITY = BigDecimal("-Infinity").freeze
      SPECIAL_DESERIALIZE = {
        "NaN" => DECODED_NAN,
        "Infinity" => DECODED_INFINITY,
        "-Infinity" => DECODED_NEG_INFINITY
      }.freeze
      SPECIAL_SERIALIZE = {
        DECODED_NAN => "NaN",
        DECODED_INFINITY => "Infinity",
        DECODED_NEG_INFINITY => "-Infinity"
      }.compare_by_identity.freeze
      private_constant :MAX_EXPONENT, :MAX_SCALE, :MAX_STRING_BYTES, :MAX_NUMERATOR_BITS, :MAX_DENOMINATOR_BITS,
        :DECODED_NAN, :DECODED_INFINITY, :DECODED_NEG_INFINITY, :SPECIAL_DESERIALIZE, :SPECIAL_SERIALIZE

      def deserialize(value, field: nil)
        return nil if value.nil?
        if value.is_a?(String)
          special = SPECIAL_DESERIALIZE[value]
          return special unless special.nil?
        end

        super
      end

      private

      def convert(value)
        return value if SPECIAL_SERIALIZE.key?(value)

        decimal = case value
        when BigDecimal then value
        when Integer
          return nil if value.bit_length > MAX_NUMERATOR_BITS

          BigDecimal(value)
        when Float then BigDecimal(value.to_s) if value.finite?
        when Rational then exact_decimal(value)
        when String
          return nil if value.bytesize > MAX_STRING_BYTES
          return nil unless DECIMAL_PATTERN.match?(value) && valid_string_exponent?(value)

          BigDecimal(value)
        end

        # Bound fixed-point expansion to PostgreSQL's unconstrained numeric limits.
        decimal if decimal&.finite? && decimal.exponent <= MAX_EXPONENT && decimal.scale <= MAX_SCALE
      end

      def valid_string_exponent?(value)
        idx = value.rindex(/[eE]/)
        return true unless idx

        exp_str = value[(idx + 1)..]
        return false if exp_str.bytesize > 10

        exp_str.to_i.between?(-1_000_000, 1_000_000)
      end

      def exact_decimal(value)
        num = value.numerator
        den = value.denominator
        return nil if num.bit_length > MAX_NUMERATOR_BITS || den.bit_length > MAX_DENOMINATOR_BITS

        scale = terminating_decimal_scale(den)
        return nil unless scale

        int_digits = (num.abs >= den) ? ((num.abs.bit_length - den.bit_length) * 302 / 1000) + 3 : 1
        precision = int_digits + scale + 1
        decimal = BigDecimal(value, precision)
        decimal if decimal.to_r == value
      end

      def terminating_decimal_scale(denominator)
        d = denominator
        twos = 0
        while (d & 1) == 0
          d >>= 1
          twos += 1
          return nil if twos > MAX_SCALE
        end
        fives = 0
        while (d % 5) == 0
          d /= 5
          fives += 1
          return nil if fives > MAX_SCALE
        end
        return nil unless d == 1

        (twos > fives) ? twos : fives
      end

      def encode(value)
        SPECIAL_SERIALIZE.fetch(value) { value.to_s("F") }
      end
    end
  end
end
