# frozen_string_literal: true

require "date"
require "time"
require "value_record/types/codec"

module ValueRecord
  module Types
    class TimestampTzCodec < Codec
      TIMESTAMP = /\A
        (\d{4,})-(\d{2})-(\d{2})[T\x20]
        ([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.(\d+))?
        (
          Z|
          ([+-])([01]\d|2[0-3])
          (?::([0-5]\d)(?::([0-5]\d))?|([0-5]\d))?
        )?
        (?:\s+(BC))?
      \z/ix

      GERMAN_TIMESTAMP = /\A
        (\d{2})\.(\d{2})\.(\d{4,})\x20
        ([01]\d|2[0-3]):([0-5]\d):([0-5]\d)(?:\.(\d+))?
        (?:\x20(UTC|GMT|Z|[+-][01]\d(?::?[0-5]\d(?::[0-5]\d)?)?|[A-Z]{2,5}))?
        (?:\s+(BC))?
      \z/ix

      SPECIAL_TIMESTAMPS = {
        "infinity" => Float::INFINITY,
        "-infinity" => -Float::INFINITY
      }.freeze
      private_constant :GERMAN_TIMESTAMP, :SPECIAL_TIMESTAMPS

      def deserialize(value, field: nil)
        return nil if value.nil?
        if value.is_a?(String)
          special = SPECIAL_TIMESTAMPS[value]
          return special unless special.nil?

          parsed = parse(value, allow_extended_years: true) || parse_german(value)
          return parsed.freeze unless parsed.nil?
        elsif value.instance_of?(Time)
          return value.getutc.floor(6).freeze
        end

        super
      end

      private

      def convert(value)
        case value
        when Time
          utc = if value.instance_of?(Time) && value.utc? && (value.nsec % 1000 == 0)
            value.frozen? ? value : value.dup
          else
            value.getutc.floor(6)
          end
          return nil unless utc.year.between?(1, 9999)

          utc
        when DateTime
          utc = value.to_time.getutc.floor(6)
          return nil unless utc.year.between?(1, 9999)

          utc
        when String
          parse(value)
        end
      end

      def parse_german(value)
        match = GERMAN_TIMESTAMP.match(value)
        return unless match
        return unless match[8] || type_name == :timestamp

        day = match[1].to_i
        month = match[2].to_i
        year = match[3].to_i
        year = 1 - year if match[9]
        return unless Date.valid_date?(year, month, day, Date::GREGORIAN)

        hour = match[4].to_i
        minute = match[5].to_i
        second = match[6].to_i
        usec = parse_usec(value, match.begin(7), match.end(7))
        tz = match[8]
        if tz.nil? || tz == "UTC" || tz == "GMT" || tz == "Z"
          Time.utc(year, month, day, hour, minute, second, usec)
        elsif /\A([+-])([01]\d)(?::?([0-5]\d)(?::([0-5]\d))?)?\z/.match?(tz)
          m = /\A([+-])([01]\d)(?::?([0-5]\d)(?::([0-5]\d))?)?\z/.match(tz)
          offset = (m[2].to_i * 3600) + (m[3].to_i * 60) + m[4].to_i
          offset = -offset if m[1] == "-"
          Time.utc(year, month, day, hour, minute, second, usec) - offset
        else
          Time.parse("#{year}-#{format("%02d", month)}-#{format("%02d", day)} #{match[4]}:#{match[5]}:#{match[6]}.#{format("%06d", usec)} #{tz}").getutc.floor(6)
        end
      rescue ArgumentError
        nil
      end

      def parse(value, allow_extended_years: false)
        match = TIMESTAMP.match(value)
        return unless match
        return unless match.begin(8) || type_name == :timestamp
        return if !allow_extended_years && (match[14] || match.end(1) - match.begin(1) != 4)

        year = parse_digits(value, match.begin(1), match.end(1) - match.begin(1))
        year = 1 - year if match[14]
        month = parse_digits(value, match.begin(2), 2)
        day = parse_digits(value, match.begin(3), 2)
        return unless Date.valid_date?(year, month, day, Date::GREGORIAN)

        hour = parse_digits(value, match.begin(4), 2)
        minute = parse_digits(value, match.begin(5), 2)
        second = parse_digits(value, match.begin(6), 2)
        usec = parse_usec(value, match.begin(7), match.end(7))

        offset = zone_offset(value, match)
        utc = Time.utc(year, month, day, hour, minute, second, usec)
        offset.zero? ? utc : utc - offset
      end

      def parse_digits(str, start, length)
        result = 0
        idx = 0
        while idx < length
          result = (result * 10) + (str.getbyte(start + idx) - 48)
          idx += 1
        end
        result
      end

      def parse_usec(str, start, finish)
        return 0 unless start

        length = finish - start
        length = 6 if length > 6
        usec = 0
        scale = 100_000
        idx = 0
        while idx < length
          usec += (str.getbyte(start + idx) - 48) * scale
          scale /= 10
          idx += 1
        end
        usec
      end

      def zone_offset(str, match)
        sign_pos = match.begin(9)
        return 0 unless sign_pos

        hours = parse_digits(str, match.begin(10), 2)
        minute_pos = match.begin(11) || match.begin(13)
        minutes = minute_pos ? parse_digits(str, minute_pos, 2) : 0
        second_pos = match.begin(12)
        seconds = second_pos ? parse_digits(str, second_pos, 2) : 0
        offset = (hours * 3600) + (minutes * 60) + seconds
        (str.getbyte(sign_pos) == 45) ? -offset : offset
      end

      def encode(value)
        value.iso8601(6)
      end
    end
  end
end
