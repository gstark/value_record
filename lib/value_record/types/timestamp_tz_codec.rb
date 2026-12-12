# frozen_string_literal: true

require "date"
require "time"
require "value_record/types/codec"

module ValueRecord
  module Types
    class TimestampTzCodec < Codec
      TIMESTAMP = /\A
        (?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})[T\x20]
        (?<hour>[01]\d|2[0-3]):(?<minute>[0-5]\d):(?<second>[0-5]\d)(?:\.(?<fraction>\d+))?
        (?<zone>
          Z|
          (?<zone_sign>[+-])(?<zone_hour>[01]\d|2[0-3])
          (?::(?<zone_minute>[0-5]\d)(?::(?<zone_second>[0-5]\d))?|(?<zone_compact_minute>[0-5]\d))?
        )?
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

        year = match[:year].to_i
        month = match[:month].to_i
        day = match[:day].to_i
        return unless Date.valid_date?(year, month, day, Date::GREGORIAN)

        second = match[:second].to_i
        if (fraction = match[:fraction])
          usec = fraction.byteslice(0, 6).ljust(6, "0").to_i
          second += Rational(usec, 1_000_000)
        end

        Time.new(year, month, day, match[:hour].to_i, match[:minute].to_i, second, zone_offset(match))
      end

      def zone_offset(match)
        sign = match[:zone_sign]
        return 0 unless sign

        minutes = (match[:zone_minute] || match[:zone_compact_minute]).to_i
        offset = (match[:zone_hour].to_i * 3600) + (minutes * 60) + match[:zone_second].to_i
        (sign == "-") ? -offset : offset
      end

      def encode(value)
        value.iso8601(6)
      end
    end
  end
end
