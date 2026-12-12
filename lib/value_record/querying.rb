# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/relation"
require "value_record/relation/executor"
require "value_record/relation/predicate_builder"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  module Querying
    UNSPECIFIED = Object.new.freeze
    CACHE_MUTEX = Mutex.new
    private_constant :UNSPECIFIED, :CACHE_MUTEX

    class LazyPredicateBuilder
      def initialize(model)
        @model = model
        @mutex = Mutex.new
        @cached_table_name = nil
        @cached_metadata = nil
        @cached_registry = nil
        @cached_builder = nil
      end

      def build_from_hash(attributes)
        resolve.build_from_hash(attributes)
      end

      def build(attribute, value)
        resolve.build(attribute, value)
      end

      def build_bind_attribute(column_name, value)
        resolve.build_bind_attribute(column_name, value)
      end

      private

      def resolve
        table = @model.arel_table
        metadata = @model.table_metadata
        registry = @model.type_registry

        @mutex.synchronize do
          if @cached_builder &&
              @cached_table_name == table.name &&
              @cached_metadata.equal?(metadata) &&
              @cached_registry.equal?(registry)
            return @cached_builder
          end

          @cached_table_name = table.name
          @cached_metadata = metadata
          @cached_registry = registry
          @cached_builder = Relation::PredicateBuilder.new(table, metadata, type_registry: registry)
        end
      end
    end
    private_constant :LazyPredicateBuilder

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

    def adapter
      return @adapter if defined?(@adapter)
      return superclass.adapter if respond_to?(:superclass) && superclass.respond_to?(:adapter)

      nil
    end

    def adapter=(value)
      unless value.nil? || value.respond_to?(:execute)
        raise ArgumentError, "adapter must respond to #execute or be nil"
      end

      CACHE_MUTEX.synchronize do
        @adapter = value
        @default_schema_cache_adapter = nil
        @default_schema_cache = nil
      end
    end

    def schema_cache
      return @schema_cache if defined?(@schema_cache) && !@schema_cache.nil?

      if defined?(@adapter)
        return nil if @adapter.nil?

        return default_schema_cache_for(@adapter)
      end

      if respond_to?(:superclass) && superclass.respond_to?(:schema_cache)
        return superclass.schema_cache
      end

      nil
    end

    def schema_cache=(cache)
      unless cache.nil? || cache.respond_to?(:fetch)
        raise ArgumentError, "schema_cache must respond to #fetch or be nil"
      end

      @schema_cache = cache
    end

    def type_registry
      return @type_registry if defined?(@type_registry) && !@type_registry.nil?
      return superclass.type_registry if respond_to?(:superclass) && superclass.respond_to?(:type_registry)

      Types.default_registry
    end

    def type_registry=(registry)
      valid = registry.nil? || (registry.respond_to?(:for_column) && registry.respond_to?(:resolve!))
      unless valid
        raise ArgumentError, "type_registry must respond to #for_column and #resolve!, or be nil"
      end

      @type_registry = registry
    end

    def table_metadata(primary_key: UNSPECIFIED)
      cache = schema_cache
      if cache.nil?
        label = name || inspect
        raise ConfigurationError, "no adapter or schema_cache configured for #{label}"
      end

      resolved_pk = primary_key.equal?(UNSPECIFIED) ? schema_primary_key_override : primary_key
      cache.fetch(table_name, primary_key: resolved_pk)
    end

    def predicate_builder
      if defined?(@predicate_builder)
        return @predicate_builder unless @predicate_builder.nil?
      elsif !(inherited = inherited_explicit_predicate_builder).nil? && !defined?(@adapter) && !defined?(@schema_cache)
        return inherited
      end

      return default_predicate_builder unless schema_cache.nil?

      nil
    end

    def predicate_builder=(builder)
      unless builder.nil? || builder.respond_to?(:build_from_hash) || builder.respond_to?(:call)
        raise ArgumentError, "predicate_builder must respond to #build_from_hash or #call, or be nil"
      end

      @predicate_builder = builder
    end

    def query_executor
      if defined?(@query_executor)
        return @query_executor unless @query_executor.nil?
      elsif !(inherited = inherited_explicit_query_executor).nil? && !defined?(@adapter)
        return inherited
      end

      current_adapter = adapter
      return build_default_query_executor(current_adapter) unless current_adapter.nil?

      nil
    end

    def query_executor=(executor)
      unless executor.nil? || executor.respond_to?(:call)
        raise ArgumentError, "query_executor must respond to #call or be nil"
      end

      @query_executor = executor
    end

    def all
      Relation.new(
        self,
        table: arel_table,
        executor: query_executor,
        predicate_builder: predicate_builder
      )
    end

    def none
      all.none
    end

    def joins_values
      all.joins_values
    end

    def joins(*associations)
      all.joins(*associations)
    end

    def left_joins(*associations)
      all.left_joins(*associations)
    end
    alias_method :left_outer_joins, :left_joins

    def includes_values
      all.includes_values
    end

    def includes(*associations)
      all.includes(*associations)
    end

    def preload_values
      all.preload_values
    end

    def preload(*associations)
      all.preload(*associations)
    end

    def where(*args, **kwargs)
      all.where(*args, **kwargs)
    end

    def select(*columns, **aliases, &block)
      all.select(*columns, **aliases, &block)
    end

    def reselect(*columns, **aliases, &block)
      all.reselect(*columns, **aliases, &block)
    end

    def group(*columns)
      all.group(*columns)
    end

    def having(*args, **kwargs)
      all.having(*args, **kwargs)
    end

    def order(*args, **kwargs)
      all.order(*args, **kwargs)
    end

    def reorder(*args, **kwargs)
      all.reorder(*args, **kwargs)
    end

    def reverse_order
      all.reverse_order
    end

    def limit(value)
      all.limit(value)
    end

    def offset(value)
      all.offset(value)
    end

    def distinct(value = true)
      all.distinct(value)
    end

    def find(*ids)
      all.find(*ids)
    end

    def find_each(...)
      all.find_each(...)
    end

    def find_in_batches(...)
      all.find_in_batches(...)
    end

    def find_by(*args, **kwargs)
      all.find_by(*args, **kwargs)
    end

    def find_by!(*args, **kwargs)
      all.find_by!(*args, **kwargs)
    end

    def first(limit = nil)
      all.first(limit)
    end

    def first!
      all.first!
    end

    def take(...)
      all.take(...)
    end

    def take!
      all.take!
    end

    def last(...)
      all.last(...)
    end

    def last!
      all.last!
    end

    def exists?(...)
      all.exists?(...)
    end

    def any?(&block)
      all.any?(&block)
    end

    def none?(&block)
      all.none?(&block)
    end

    def empty?
      all.empty?
    end

    def count(...)
      all.count(...)
    end

    def sum(...)
      all.sum(...)
    end

    def minimum(...)
      all.minimum(...)
    end

    def maximum(...)
      all.maximum(...)
    end

    def average(...)
      all.average(...)
    end

    def pluck(...)
      all.pluck(...)
    end

    def pick(...)
      all.pick(...)
    end

    def ids
      all.ids
    end

    private

    def default_schema_cache_for(current_adapter)
      CACHE_MUTEX.synchronize do
        if defined?(@default_schema_cache) && defined?(@default_schema_cache_adapter) &&
            @default_schema_cache_adapter.equal?(current_adapter)
          return @default_schema_cache
        end

        @default_schema_cache_adapter = current_adapter
        @default_schema_cache = Schema::Cache.for_adapter(current_adapter)
      end
    end

    def default_predicate_builder
      CACHE_MUTEX.synchronize do
        @default_predicate_builder ||= LazyPredicateBuilder.new(self)
      end
    end

    def build_default_query_executor(current_adapter)
      Relation::Executor.new(
        model: self,
        adapter: current_adapter,
        schema_cache: schema_cache,
        type_registry: type_registry,
        primary_key: schema_primary_key_override
      )
    end

    def inherited_explicit_query_executor
      return nil unless respond_to?(:superclass) && superclass.respond_to?(:explicit_query_executor, true)

      superclass.send(:explicit_query_executor)
    end

    def explicit_query_executor
      return @query_executor if defined?(@query_executor)

      inherited_explicit_query_executor
    end

    def inherited_explicit_predicate_builder
      return nil unless respond_to?(:superclass) && superclass.respond_to?(:explicit_predicate_builder, true)

      superclass.send(:explicit_predicate_builder)
    end

    def explicit_predicate_builder
      return @predicate_builder if defined?(@predicate_builder)

      inherited_explicit_predicate_builder
    end

    def schema_primary_key_override
      return nil unless respond_to?(:primary_key)

      pk = primary_key
      return nil if pk.nil? || pk == :id

      pk
    end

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
