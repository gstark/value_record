# frozen_string_literal: true

require "value_record/arel/nodes/sql_literal"

module ValueRecord
  module Arel
    # Narrow explicit PostgreSQL quoting context for Visitors::ToSql and Visitors::PostgreSQL.
    class Quoter
      CACHE_LIMIT = 1024
      LRU_PROMOTE_THRESHOLD = 512
      private_constant :CACHE_LIMIT, :LRU_PROMOTE_THRESHOLD

      def self.default
        @default ||= new
      end

      def initialize
        @table_cache = {}
        @column_cache = {}
        @mutex = Mutex.new
      end

      def quote_table_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        if name.is_a?(Symbol)
          cached = lookup_cache(@table_cache, name)
          return cached if cached

          return store_cache(@table_cache, name, quote_identifier(name.name))
        end

        key = name.to_s
        cached = lookup_cache(@table_cache, key)
        return cached if cached

        quoted = if key.include?(".")
          key.split(".", -1).map { |part| quote_identifier(part) }.join(".").freeze
        else
          quote_identifier(key)
        end
        store_cache(@table_cache, key, quoted)
      end

      def quote_column_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        key = name.is_a?(Symbol) ? name.name : name.to_s
        return "*" if key == "*"

        cached = lookup_cache(@column_cache, key)
        return cached if cached

        store_cache(@column_cache, key, quote_identifier(key))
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
        when Rational
          quote_rational(value)
        when Complex
          raise TypeError, "cannot quote Complex value"
        when Numeric
          if defined?(::BigDecimal) && value.is_a?(::BigDecimal)
            quote_big_decimal(value)
          else
            value.to_s
          end
        else
          str = value.to_s
          if str.include?("\\")
            "E'#{str.gsub("\\", "\\\\\\\\").gsub("'", "''")}'"
          else
            "'#{str.gsub("'", "''")}'"
          end
        end
      end

      private

      def quote_big_decimal(value)
        if value.finite?
          value.to_s("F")
        elsif value.nan?
          "'NaN'"
        elsif value.infinite? > 0
          "'Infinity'"
        else
          "'-Infinity'"
        end
      end

      def quote_rational(value)
        return value.numerator.to_s if value.denominator == 1

        "(#{value.numerator}::numeric / #{value.denominator})"
      end

      def quote_identifier(identifier)
        str = identifier.is_a?(Symbol) ? identifier.name : identifier.to_s
        raise ArgumentError, "Identifier cannot contain null bytes" if str.include?("\0")

        escaped = str.include?('"') ? str.gsub('"', '""') : str
        %("#{escaped}").freeze
      end

      def lookup_cache(cache, key)
        @mutex.synchronize do
          value = cache[key]
          if value && cache.size > LRU_PROMOTE_THRESHOLD
            cache.delete(key)
            cache[key.is_a?(String) ? -key : key] = value
          end
          value
        end
      end

      def store_cache(cache, key, quoted)
        @mutex.synchronize do
          cache.delete(key)
          cache.shift while cache.size >= CACHE_LIMIT
          cache[key.is_a?(String) ? -key : key] = quoted
        end
        quoted
      end
    end
  end
end
