# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/naming"
require "value_record/errors"
require "value_record/relation"
require "value_record/relation/executor"
require "value_record/relation/predicate_builder"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  module ModelConfiguration
    CACHE_MUTEX = Mutex.new
    private_constant :CACHE_MUTEX

    @config_epoch = 0

    def self.config_epoch
      @config_epoch
    end

    def self.bump_config_epoch!
      @config_epoch += 1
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
        @default_schema_cache = nil
        reset_query_cache
        ModelConfiguration.bump_config_epoch!
      end
    end

    def implicit_order_column
      return @implicit_order_column if defined?(@implicit_order_column)
      return superclass.implicit_order_column if respond_to?(:superclass) && superclass.respond_to?(:implicit_order_column)

      nil
    end

    def implicit_order_column=(value)
      valid = value.nil? || ((value.is_a?(Symbol) || value.instance_of?(String)) && ColumnName.valid?(value.to_s))
      raise ArgumentError, "implicit_order_column must be a valid column name or nil" unless valid

      @implicit_order_column = value&.to_sym
    end

    def schema_cache
      return @schema_cache if defined?(@schema_cache) && !@schema_cache.nil?

      if defined?(@adapter)
        current_adapter = @adapter
        return default_schema_cache_for(current_adapter) if current_adapter

        return nil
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
      reset_query_cache
      ModelConfiguration.bump_config_epoch!
    end

    def type_registry
      return @type_registry if defined?(@type_registry) && !@type_registry.nil?
      return superclass.type_registry if respond_to?(:superclass) && superclass.respond_to?(:type_registry)

      Types.default_registry
    end

    def type_registry=(registry)
      valid = registry.nil? || (registry.respond_to?(:for_column) && registry.respond_to?(:resolve!))
      raise ArgumentError, "type_registry must respond to #for_column and #resolve!, or be nil" unless valid

      @type_registry = registry
      reset_query_cache
      ModelConfiguration.bump_config_epoch!
    end

    private

    def reset_query_cache
      @default_executor_cache = nil
      @root_relation_cache = nil
    end

    def default_schema_cache_for(current_adapter)
      return current_adapter.default_schema_cache if current_adapter.respond_to?(:default_schema_cache)

      CACHE_MUTEX.synchronize do
        return Schema::Cache.for_adapter(current_adapter) unless current_adapter.equal?(@adapter)

        @default_schema_cache ||= Schema::Cache.for_adapter(current_adapter)
      end
    end
  end

  module Querying
    include ModelConfiguration

    UNSPECIFIED = Object.new.freeze
    CACHE_MUTEX = Mutex.new
    private_constant :UNSPECIFIED, :CACHE_MUTEX

    class LazyPredicateBuilder
      Snapshot = Data.define(:metadata, :registry, :attribute_types, :builder)
      private_constant :Snapshot

      def initialize(model, table)
        @model = model
        @table = table
        @mutex = Mutex.new
        @snapshot = nil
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

      def known_column?(key)
        @snapshot&.builder&.known_column?(key) == true
      end

      def order_node_for(key, direction)
        @snapshot&.builder&.order_node_for(key, direction)
      end

      def asc_order_list_for(key)
        @snapshot&.builder&.asc_order_list_for(key)
      end

      def nil_inequality_for_key(key)
        @snapshot&.builder&.nil_inequality_for_key(key)
      end

      def custom_handlers?
        false
      end

      def standard_predicate_builder?
        true
      end

      private

      def resolve
        metadata = @model.table_metadata(table: @table.name)
        registry = @model.type_registry
        attribute_types = @model.respond_to?(:explicit_attribute_types) ? @model.explicit_attribute_types : nil
        snap = @snapshot
        if snap && snap.metadata.equal?(metadata) &&
            snap.registry.equal?(registry) && snap.attribute_types.equal?(attribute_types)
          return snap.builder
        end

        @mutex.synchronize do
          snap = @snapshot
          if snap && snap.metadata.equal?(metadata) &&
              snap.registry.equal?(registry) && snap.attribute_types.equal?(attribute_types)
            return snap.builder
          end

          builder = Relation::PredicateBuilder.new(@table, metadata, type_registry: registry, attribute_types:)
          @snapshot = Snapshot.new(metadata:, registry:, attribute_types:, builder:)
          builder
        end
      end
    end
    private_constant :LazyPredicateBuilder

    ExecutorCache = Data.define(:adapter, :schema_cache, :type_registry, :primary_key, :executor)
    RootRelationCache = Data.define(:epoch, :relation_class, :table, :executor, :predicate_builder, :relation)
    private_constant :ExecutorCache, :RootRelationCache

    def table_name(value = UNSPECIFIED)
      return self.table_name = value unless value.equal?(UNSPECIFIED)
      return @table_name if defined?(@table_name) && !@table_name.nil?

      derive_default_table_name
    end

    def table_name=(value)
      if value.nil?
        @table_name = nil
        @arel_table_cache = nil
        @default_predicate_builder = nil
        @root_relation_cache = nil
        ModelConfiguration.bump_config_epoch!
        return
      end

      unless value.is_a?(String) || value.is_a?(Symbol)
        raise ArgumentError, "table_name must be a String, Symbol, or nil"
      end

      normalized = value.to_s
      raise ArgumentError, "table_name cannot be empty" if normalized.empty?

      @table_name = normalized.dup.freeze
      @arel_table_cache = nil
      @default_predicate_builder = nil
      @root_relation_cache = nil
      ModelConfiguration.bump_config_epoch!
    end

    def arel_table
      current_name = table_name
      cached = @arel_table_cache if defined?(@arel_table_cache)
      return cached if cached && cached.name == current_name

      @arel_table_cache = Arel::Table.new(current_name).freeze
    end

    def table_metadata(primary_key: UNSPECIFIED, table: table_name)
      cache = schema_cache
      if cache.nil?
        label = name || inspect
        raise ConfigurationError, "no adapter or schema_cache configured for #{label}"
      end

      resolved_pk = primary_key.equal?(UNSPECIFIED) ? schema_primary_key_override : primary_key
      cache.fetch(table, primary_key: resolved_pk)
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
      ModelConfiguration.bump_config_epoch!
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
      ModelConfiguration.bump_config_epoch!
    end

    def all
      cached_root_relation(Relation)
    end

    def none = all.none
    def joins_values = all.joins_values
    def joins(*associations) = all.joins(*associations)
    def left_joins(*associations) = all.left_joins(*associations)
    alias_method :left_outer_joins, :left_joins

    def includes_values = all.includes_values
    def includes(*associations) = all.includes(*associations)
    def preload_values = all.preload_values
    def preload(*associations) = all.preload(*associations)
    def where(*args, **kwargs) = all.where(*args, **kwargs)
    def select(*columns, **aliases, &block) = all.select(*columns, **aliases, &block)
    def reselect(*columns, **aliases, &block) = all.reselect(*columns, **aliases, &block)
    def group(*columns) = all.group(*columns)
    def having(*args, **kwargs) = all.having(*args, **kwargs)
    def order(*args, **kwargs) = all.order(*args, **kwargs)
    def reorder(*args, **kwargs) = all.reorder(*args, **kwargs)
    def reverse_order = all.reverse_order
    def limit(value) = all.limit(value)
    def offset(value) = all.offset(value)
    def distinct(value = true) = all.distinct(value)
    def lock(clause = true) = all.lock(clause)

    def find(id = UNSPECIFIED, *rest)
      return all.find(id) if rest.empty? && !id.equal?(UNSPECIFIED)

      id.equal?(UNSPECIFIED) ? all.find : all.find(id, *rest)
    end

    def find_each(...) = all.find_each(...)
    def find_in_batches(...) = all.find_in_batches(...)
    def find_by(*args, **kwargs) = all.find_by(*args, **kwargs)
    def find_by!(*args, **kwargs) = all.find_by!(*args, **kwargs)
    def first(limit = nil) = all.first(limit)
    def first! = all.first!
    def take(...) = all.take(...)
    def take! = all.take!
    def last(...) = all.last(...)
    def last! = all.last!
    def exists?(...) = all.exists?(...)
    def any?(&block) = all.any?(&block)
    def none?(&block) = all.none?(&block)
    def empty? = all.empty?
    def count(...) = all.count(...)
    def sum(...) = all.sum(...)
    def minimum(...) = all.minimum(...)
    def maximum(...) = all.maximum(...)
    def average(...) = all.average(...)
    def pluck(...) = all.pluck(...)
    def pick(...) = all.pick(...)
    def ids = all.ids

    private

    def default_predicate_builder
      return @default_predicate_builder if defined?(@default_predicate_builder) && @default_predicate_builder

      CACHE_MUTEX.synchronize do
        @default_predicate_builder ||= LazyPredicateBuilder.new(self, arel_table)
      end
    end

    def build_default_query_executor(current_adapter)
      current_cache = schema_cache
      current_registry = type_registry
      current_pk = schema_primary_key_override
      cached = @default_executor_cache if defined?(@default_executor_cache)
      if cached && cached.adapter.equal?(current_adapter) && cached.schema_cache.equal?(current_cache) &&
          cached.type_registry.equal?(current_registry) && cached.primary_key == current_pk
        return cached.executor
      end

      executor = Relation::Executor.new(
        model: self,
        adapter: current_adapter,
        schema_cache: current_cache,
        type_registry: current_registry,
        primary_key: current_pk
      )
      @default_executor_cache = ExecutorCache.new(
        adapter: current_adapter,
        schema_cache: current_cache,
        type_registry: current_registry,
        primary_key: current_pk,
        executor:
      )
      executor
    end

    def cached_root_relation(rel_class)
      epoch = ModelConfiguration.config_epoch
      cached = @root_relation_cache if defined?(@root_relation_cache)
      if cached && cached.epoch == epoch && cached.relation_class.equal?(rel_class) &&
          cached.table.name == table_name
        return cached.relation
      end

      table = arel_table
      executor = query_executor
      builder = predicate_builder
      if cached && cached.relation_class.equal?(rel_class) && cached.table.equal?(table) &&
          cached.executor.equal?(executor) && cached.predicate_builder.equal?(builder)
        @root_relation_cache = RootRelationCache.new(
          epoch:,
          relation_class: rel_class,
          table:,
          executor:,
          predicate_builder: builder,
          relation: cached.relation
        )
        return cached.relation
      end

      relation = rel_class.new(self, table:, executor:, predicate_builder: builder)
      @root_relation_cache = RootRelationCache.new(
        epoch:,
        relation_class: rel_class,
        table:,
        executor:,
        predicate_builder: builder,
        relation:
      )
      relation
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
      if respond_to?(:primary_key_explicit?)
        return nil unless primary_key_explicit?

        return primary_key.nil? ? false : primary_key
      end

      pk = primary_key
      return nil if pk.nil? || pk == :id

      pk
    end

    def derive_default_table_name
      class_name = name
      if class_name.nil? || class_name.empty?
        raise ConfigurationError, "table_name must be configured for anonymous class #{inspect}"
      end

      if defined?(@derived_table_name_for) && @derived_table_name_for.equal?(class_name)
        return @derived_table_name
      end

      basename = class_name.split("::").last
      @derived_table_name = Associations::Naming.pluralize(Associations::Naming.underscore(basename)).freeze
      @derived_table_name_for = class_name
      @derived_table_name
    end
  end
end
