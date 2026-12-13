# frozen_string_literal: true

require "value_record/arel/nodes/sql_literal"

module ValueRecord
  module Arel
    # Narrow explicit PostgreSQL quoting context for Visitors::ToSql and Visitors::PostgreSQL.
    class Quoter
      CACHE_LIMIT = 1024
      LRU_PROMOTE_THRESHOLD = 512
      UNQUOTED_IDENTIFIER = /\A[a-z_][a-z0-9_]*\z/
      # PostgreSQL reserved (R) and type/function-name (T) keywords from pg_get_keywords().
      RESERVED_KEYWORDS = %w[
        all analyse analyze and any array as asc asymmetric authorization
        binary both
        case cast check collate collation column concurrently constraint create cross
        current_catalog current_date current_role current_schema current_time
        current_timestamp current_user
        default deferrable desc distinct do
        else end except
        false fetch for foreign freeze from full
        grant group
        having
        ilike in initially inner intersect into is isnull
        join
        lateral leading left like limit localtime localtimestamp
        natural not notnull null
        offset on only or order outer overlaps
        placing primary
        references returning right
        select session_user similar some symmetric system_user
        table tablesample then to trailing true
        union unique user using
        variadic verbose
        when where window with
      ].each_with_object({}) { |word, set| set[word] = true }.freeze
      private_constant :CACHE_LIMIT, :LRU_PROMOTE_THRESHOLD, :UNQUOTED_IDENTIFIER, :RESERVED_KEYWORDS

      def self.default
        @default ||= new
      end

      def self.unquoted_identifier?(name)
        name.is_a?(String) && UNQUOTED_IDENTIFIER.match?(name) && !RESERVED_KEYWORDS.key?(name)
      end

      def initialize
        @table_cache = {}
        @column_cache = {}
        @mutex = Mutex.new
      end

      def quote_table_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        key = name.is_a?(Symbol) ? name.name : name.to_s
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
        when Time
          "'#{value.getutc.strftime("%Y-%m-%dT%H:%M:%S.%6NZ")}'"
        else
          if defined?(::DateTime) && value.is_a?(::DateTime)
            "'#{value.new_offset(0).strftime("%Y-%m-%dT%H:%M:%S.%6NZ")}'"
          else
            str = value.to_s
            if str.include?("\\")
              "E'#{str.gsub("\\", "\\\\\\\\").gsub("'", "''")}'"
            else
              "'#{str.gsub("'", "''")}'"
            end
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
