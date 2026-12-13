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
        (?:\x20(UTC|GMT|Z|[+-][01]\d(?::?[0-5]\d(?::[0-5]\d)?)?))?
        (?:\s+(BC))?
      \z/ix

      MIN_YEAR = -4712
      MAX_YEAR = 294_276
      SPECIAL_TIMESTAMPS = {
        "infinity" => Float::INFINITY,
        "-infinity" => -Float::INFINITY
      }.freeze
      private_constant :MIN_YEAR, :MAX_YEAR, :GERMAN_TIMESTAMP, :SPECIAL_TIMESTAMPS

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
        when Float
          value if value.infinite?
        when Time
          utc = if value.instance_of?(Time) && value.utc? && microsecond_precision?(value)
            value.frozen? ? value : value.dup
          else
            value.getutc.floor(6)
          end
          return nil unless utc.year.between?(MIN_YEAR, MAX_YEAR)

          utc
        when DateTime
          utc = value.to_time.getutc.floor(6)
          return nil unless utc.year.between?(MIN_YEAR, MAX_YEAR)

          utc
        when String
          parse(value)
        end
      end

      def microsecond_precision?(value)
        subsec = value.subsec
        subsec == 0 || (subsec * 1_000_000).denominator == 1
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
        if tz.nil? || tz.casecmp?("UTC") || tz.casecmp?("GMT") || tz.casecmp?("Z")
          Time.utc(year, month, day, hour, minute, second, usec)
        elsif (m = /\A([+-])([01]\d)(?::?([0-5]\d)(?::([0-5]\d))?)?\z/.match(tz))
          offset = (m[2].to_i * 3600) + (m[3].to_i * 60) + m[4].to_i
          offset = -offset if m[1] == "-"
          Time.utc(year, month, day, hour, minute, second, usec) - offset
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
        normalized = offset.zero? ? utc : utc - offset
        return nil if !allow_extended_years && !normalized.year.between?(1, 9999)

        normalized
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
        return "infinity" if value == Float::INFINITY
        return "-infinity" if value == -Float::INFINITY

        year = value.year
        if year <= 0
          format(
            "%04d-%02d-%02d %02d:%02d:%02d.%06d+00 BC",
            1 - year, value.month, value.day, value.hour, value.min, value.sec, value.usec
          )
        elsif year > 9999
          format(
            "%04d-%02d-%02dT%02d:%02d:%02d.%06dZ",
            year, value.month, value.day, value.hour, value.min, value.sec, value.usec
          )
        else
          value.iso8601(6)
        end
      end
    end
  end
end
