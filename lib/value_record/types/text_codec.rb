# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class TextCodec < Codec
      private

      def convert(value)
        return unless value.is_a?(String)

        text = value.encode(Encoding::UTF_8)
        text if text.valid_encoding? && !text.include?("\0")
      end
    end
  end
end
