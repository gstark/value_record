# frozen_string_literal: true

require "date"
require "value_record/types/codec"

module ValueRecord
  module Types
    class DateCodec < Codec
      private

      def convert(value)
        if value.instance_of?(Date)
          return nil unless value.year.between?(1, 9999)

          value.dup
        elsif value.is_a?(String) && /\A\d{4}-\d{2}-\d{2}\z/.match?(value)
          Date.iso8601(value, Date::GREGORIAN)
        end
      end

      def encode(value)
        value.iso8601
      end
    end
  end
end
