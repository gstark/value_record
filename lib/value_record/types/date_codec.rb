# frozen_string_literal: true

require "date"
require "value_record/types/codec"

module ValueRecord
  module Types
    class DateCodec < Codec
      MIN_YEAR = -4712
      MAX_YEAR = 5_874_897
      PG_DATE = /\A(\d{4,})-(\d{2})-(\d{2})(?:\s+(BC))?\z/i
      GERMAN_DATE = /\A(\d{2})\.(\d{2})\.(\d{4,})(?:\s+(BC))?\z/i
      SPECIAL_DATES = {
        "infinity" => Float::INFINITY,
        "-infinity" => -Float::INFINITY
      }.freeze
      private_constant :MIN_YEAR, :MAX_YEAR, :PG_DATE, :GERMAN_DATE, :SPECIAL_DATES

      def deserialize(value, field: nil)
        return nil if value.nil?
        if value.is_a?(String)
          special = SPECIAL_DATES[value]
          return special unless special.nil?

          if (match = PG_DATE.match(value))
            year = match[1].to_i
            year = 1 - year if match[4]
            month = match[2].to_i
            day = match[3].to_i
            return Date.new(year, month, day, Date::GREGORIAN).freeze if Date.valid_date?(year, month, day, Date::GREGORIAN)
          elsif (match = GERMAN_DATE.match(value))
            day = match[1].to_i
            month = match[2].to_i
            year = match[3].to_i
            year = 1 - year if match[4]
            return Date.new(year, month, day, Date::GREGORIAN).freeze if Date.valid_date?(year, month, day, Date::GREGORIAN)
          end
        elsif value.instance_of?(Date)
          return value.gregorian.freeze
        end

        super
      end

      private

      def convert(value)
        if value.instance_of?(Date)
          gregorian = value.gregorian
          return nil unless gregorian.year.between?(MIN_YEAR, MAX_YEAR)

          gregorian
        elsif value.is_a?(Float)
          value if value.infinite?
        elsif value.is_a?(Date::Infinity)
          direction = value.infinite?
          return nil unless direction

          direction.positive? ? Float::INFINITY : -Float::INFINITY
        elsif value.is_a?(String) && /\A\d{4}-\d{2}-\d{2}\z/.match?(value)
          parsed = Date.iso8601(value, Date::GREGORIAN)
          parsed.year.between?(1, 9999) ? parsed : nil
        end
      end

      def encode(value)
        return "infinity" if value == Float::INFINITY
        return "-infinity" if value == -Float::INFINITY

        gregorian = value.gregorian
        year = gregorian.year
        if year <= 0
          format("%04d-%02d-%02d BC", 1 - year, gregorian.month, gregorian.day)
        elsif year > 9999
          format("%04d-%02d-%02d", year, gregorian.month, gregorian.day)
        else
          gregorian.iso8601
        end
      end
    end
  end
end
