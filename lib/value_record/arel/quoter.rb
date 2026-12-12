# frozen_string_literal: true

require "value_record/arel/nodes/sql_literal"

module ValueRecord
  module Arel
    # Narrow explicit PostgreSQL quoting context for Visitors::ToSql and Visitors::PostgreSQL.
    class Quoter
      def quote_table_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        name.to_s.split(".", -1).map { |part| quote_identifier(part) }.join(".")
      end

      def quote_column_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral) || name.to_s == "*"

        quote_identifier(name)
      end

      def quote(value)
        case value
        when Nodes::SqlLiteral
          value.to_s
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

      private

      def quote_identifier(identifier)
        %("#{identifier.to_s.gsub('"', '""')}")
      end
    end
  end
end
