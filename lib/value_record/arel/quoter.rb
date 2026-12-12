# frozen_string_literal: true

module ValueRecord
  module Arel
    # Minimal explicit quoting context for Visitors::ToSql using PostgreSQL identifier quoting.
    class Quoter
      def quote_table_name(name)
        name.to_s.split(".").map { |part| quote_column_name(part) }.join(".")
      end

      def quote_column_name(name)
        %("#{name.to_s.gsub('"', '""')}")
      end

      def quote(value)
        case value
        when nil
          "NULL"
        when true
          "TRUE"
        when false
          "FALSE"
        when Integer
          value.to_s
        when Float
          value.finite? ? value.to_s : "'#{value}'"
        when Numeric
          value.to_s
        else
          "'#{value.to_s.gsub("'", "''")}'"
        end
      end
    end
  end
end
