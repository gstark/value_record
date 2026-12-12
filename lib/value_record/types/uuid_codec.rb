# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class UuidCodec < Codec
      UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

      private

      def convert(value)
        value.downcase.encode(Encoding::UTF_8) if value.is_a?(String) && UUID.match?(value)
      end
    end
  end
end
