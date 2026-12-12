# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class IntegerCodec < Codec
      def initialize(type_name, bits:)
        limit = 2**(bits - 1)
        @range = -limit...limit
        super(type_name)
      end

      def cast(value, field: nil)
        integer = super
        return integer if integer.nil? || @range.cover?(integer)

        raise RangeError.new(type_name:, field:)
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
