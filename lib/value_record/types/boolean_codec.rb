# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class BooleanCodec < Codec
      def deserialize(value, field: nil)
        case value
        when "t" then true
        when "f" then false
        else super
        end
      end

      private

      def convert(value)
        value if value.equal?(true) || value.equal?(false)
      end

      def encode(value)
        value ? "t" : "f"
      end
    end
  end
end
