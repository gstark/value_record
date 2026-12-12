# frozen_string_literal: true

require "value_record/arel/nodes/sql_literal"

module ValueRecord
  module Arel
    # Narrow explicit PostgreSQL quoting context for Visitors::ToSql and Visitors::PostgreSQL.
    class Quoter
      CACHE_LIMIT = 512
      private_constant :CACHE_LIMIT

      def self.default
        @default ||= new
      end

      def initialize
        @table_cache = {}.freeze
        @column_cache = {}.freeze
        @mutex = Mutex.new
      end

      def quote_table_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        key = name.is_a?(Symbol) ? name.name : name.to_s
        if (cached = @table_cache[key])
          return cached
        end

        quoted = if key.include?(".")
          key.split(".", -1).map { |part| quote_identifier(part) }.join(".").freeze
        else
          quote_identifier(key)
        end
        cache_table_name(key, quoted)
      end

      def quote_column_name(name)
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        key = name.is_a?(Symbol) ? name.name : name.to_s
        return "*" if key == "*"

        if (cached = @column_cache[key])
          return cached
        end

        cache_column_name(key, quote_identifier(key))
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
          str = value.to_s
          if str.include?("\\")
            "E'#{str.gsub("\\", "\\\\\\\\").gsub("'", "''")}'"
          else
            "'#{str.gsub("'", "''")}'"
          end
        end
      end

      private

      def quote_identifier(identifier)
        str = identifier.is_a?(Symbol) ? identifier.name : identifier.to_s
        raise ArgumentError, "Identifier cannot contain null bytes" if str.include?("\0")

        escaped = str.include?('"') ? str.gsub('"', '""') : str
        %("#{escaped}").freeze
      end

      def cache_table_name(key, quoted)
        @mutex.synchronize do
          next_cache = (@table_cache.size >= CACHE_LIMIT) ? {} : @table_cache.dup
          next_cache[-key] = quoted
          @table_cache = next_cache.freeze
        end
        quoted
      end

      def cache_column_name(key, quoted)
        @mutex.synchronize do
          next_cache = (@column_cache.size >= CACHE_LIMIT) ? {} : @column_cache.dup
          next_cache[-key] = quoted
          @column_cache = next_cache.freeze
        end
        quoted
      end
    end
  end
end
