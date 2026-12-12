# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/relation"

module ValueRecord
  module Querying
    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    def table_name(value = UNSPECIFIED)
      return self.table_name = value unless value.equal?(UNSPECIFIED)
      return @table_name if defined?(@table_name) && !@table_name.nil?

      derive_default_table_name
    end

    def table_name=(value)
      if value.nil?
        @table_name = nil
        return
      end

      unless value.is_a?(String) || value.is_a?(Symbol)
        raise ArgumentError, "table_name must be a String, Symbol, or nil"
      end

      normalized = value.to_s
      if normalized.empty?
        raise ArgumentError, "table_name cannot be empty"
      end

      @table_name = normalized.dup.freeze
    end

    def arel_table
      Arel::Table.new(table_name).freeze
    end

    def query_executor
      return @query_executor if defined?(@query_executor)
      return superclass.query_executor if respond_to?(:superclass) && superclass.respond_to?(:query_executor)

      nil
    end

    def query_executor=(executor)
      unless executor.nil? || executor.respond_to?(:call)
        raise ArgumentError, "query_executor must respond to #call or be nil"
      end

      @query_executor = executor
    end

    def all
      Relation.new(self, table: arel_table, executor: query_executor)
    end

    def where(*args, **kwargs)
      all.where(*args, **kwargs)
    end

    def order(*args, **kwargs)
      all.order(*args, **kwargs)
    end

    def limit(value)
      all.limit(value)
    end

    private

    def derive_default_table_name
      class_name = name
      if class_name.nil? || class_name.empty?
        raise ConfigurationError, "table_name must be configured for anonymous class #{inspect}"
      end

      basename = class_name.split("::").last
      pluralize_word(underscore_name(basename)).freeze
    end

    def underscore_name(basename)
      basename
        .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
        .gsub(/([a-z\d])([A-Z])/, '\1_\2')
        .downcase
    end

    def pluralize_word(word)
      if word.end_with?("s", "x", "z", "ch", "sh")
        "#{word}es"
      elsif /[^aeiou]y\z/.match?(word)
        "#{word.delete_suffix("y")}ies"
      else
        "#{word}s"
      end
    end
  end
end
