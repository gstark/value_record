# frozen_string_literal: true

require "date"
require "time"
require "value_record/types/codec"

module ValueRecord
  module Types
    class TimestampTzCodec < Codec
      TIMESTAMP = /\A
        \d{4}-\d{2}-\d{2}[T\x20]
        (?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?
        (?<zone>Z|[+-](?:[01]\d|2[0-3])(?::?[0-5]\d)?)?
      \z/x

      private

      def convert(value)
        time = case value
        when Time then value
        when DateTime then value.to_time
        when String then parse(value)
        end
        time&.getutc&.floor(6)
      end

      def parse(value)
        match = TIMESTAMP.match(value)
        return unless match
        return unless match[:zone] || type_name == :timestamp

        # DateTime rejects impossible dates and defaults a missing offset to UTC.
        DateTime.iso8601(value.tr(" ", "T"), Date::GREGORIAN).to_time
      end

      def encode(value)
        value.iso8601(6)
      end
    end
  end
end
