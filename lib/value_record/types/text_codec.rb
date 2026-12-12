# frozen_string_literal: true

require "value_record/types/codec"

module ValueRecord
  module Types
    class TextCodec < Codec
      private

      def convert(value)
        return unless value.is_a?(String)

        if value.instance_of?(String) && value.encoding == Encoding::UTF_8
          return unless value.valid_encoding? && !value.include?("\0")

          return value.frozen? ? value : value.dup
        end

        text = value.encode(Encoding::UTF_8)
        text if text.valid_encoding? && !text.include?("\0")
      end
    end
  end
end
