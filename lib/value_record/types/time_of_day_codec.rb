# frozen_string_literal: true

require "date"
require "value_record/types/codec"

module ValueRecord
  module Types
    class TimeOfDayCodec < Codec
      CLOCK = /\A([01]\d|2[0-4]):([0-5]\d)(?::([0-5]\d)(?:\.(\d+))?)?\z/
      END_OF_DAY = Time.utc(2000, 1, 2).freeze
      private_constant :CLOCK, :END_OF_DAY

      private

      def convert(value)
        case value
        when Time, DateTime
          # This exact sentinel preserves PostgreSQL's distinct 24:00 value.
          return END_OF_DAY if value.is_a?(Time) && value.utc? && value == END_OF_DAY

          fraction = value.is_a?(Time) ? value.subsec : value.sec_fraction
          Time.utc(2000, 1, 1, value.hour, value.min, value.sec, (fraction * 1_000_000).floor)
        when String
          match = CLOCK.match(value)
          return unless match

          hour, minute, second = match.captures.take(3).map(&:to_i)
          fraction = match[4]
          if hour == 24
            return END_OF_DAY if minute.zero? && second.zero? && (!fraction || !fraction.match?(/[1-9]/))

            return
          end
          usec = fraction ? fraction[0, 6].ljust(6, "0").to_i : 0
          Time.utc(2000, 1, 1, hour, minute, second, usec)
        end
      end

      def encode(value)
        return "24:00:00" if value == END_OF_DAY

        format("%02d:%02d:%02d.%06d", value.hour, value.min, value.sec, value.usec).freeze
      end
    end
  end
end
