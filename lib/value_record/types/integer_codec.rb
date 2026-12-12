# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class IntegerCodec < Codec
      def initialize(type_name, bits:)
        limit = 2**(bits - 1)
        @min = -limit
        @max = limit - 1
        super(type_name)
      end

      def cast(value, field: nil)
        return nil if value.nil?

        integer = if value.is_a?(Integer)
          value
        elsif value.is_a?(String) && /\A[+-]?\d+\z/.match?(value)
          Integer(value, 10)
        else
          raise CastError.new(type_name:, field:)
        end

        return integer if integer.between?(@min, @max)

        raise RangeError.new(type_name:, field:)
      rescue ArgumentError, EncodingError
        raise CastError.new(type_name:, field:), cause: nil
      end

      private

      def convert(value)
        case value
        when Integer then value
        when String then Integer(value, 10) if /\A[+-]?\d+\z/.match?(value)
        end
      end
    end
  end
end
