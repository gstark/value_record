# frozen_string_literal: true

require "value_record/types/errors"

module ValueRecord
  module Types
    class Codec
      DECIMAL_PATTERN = /\A[+-]?(?:\d+|\d*\.\d+)(?:[eE][+-]?\d+)?\z/

      attr_reader :type_name

      def initialize(type_name)
        @type_name = type_name.to_sym
        freeze
      end

      def cast(value, field: nil)
        return if value.nil?

        result = convert(value)
        raise CastError.new(type_name:, field:) if result.nil?

        result.freeze
      rescue ArgumentError, EncodingError, ::RangeError
        # Parser exceptions can include the input in their messages.
        raise CastError.new(type_name:, field:), cause: nil
      end

      def serialize(value, field: nil)
        canonical = cast(value, field:)
        encode(canonical) unless canonical.nil?
      end

      def deserialize(value, field: nil)
        cast(value, field:)
      end

      private

      def encode(value)
        value.to_s
      end
    end
  end
end
