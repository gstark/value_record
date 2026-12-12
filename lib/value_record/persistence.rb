# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  module Persistence
    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    module SchemaCacheStore
      @caches = ObjectSpace::WeakKeyMap.new
      @mutex = Mutex.new

      def self.for_adapter(adapter)
        @mutex.synchronize do
          @caches[adapter] ||= Schema::Cache.for_adapter(adapter)
        end
      end

      def self.explicit_for(model)
        current = model
        while current
          if current.instance_variable_defined?(:@schema_cache)
            return current.instance_variable_get(:@schema_cache)
          end

          current = current.respond_to?(:superclass) ? current.superclass : nil
        end
        nil
      end
    end
    private_constant :SchemaCacheStore

    class Inserter
      def initialize(model)
        @model = model
      end

      def call(attributes, kwargs)
        normalized = normalize_attributes(attributes, kwargs)
        adapter = resolve_adapter!
        table_name = resolve_table_name!
        registry = @model.type_registry
        table_metadata = resolve_schema_cache(adapter).fetch(table_name)
        bound_values = prepare_values(normalized, table_metadata, registry)

        compiled = Arel::WriteCompiler.compile_insert(
          table: table_name,
          values: bound_values,
          returning: [Arel.sql("*")]
        )
        result = adapter.execute(compiled.sql, compiled.binds, category: :insert)
        rows = RowMapper.new(
          model: @model,
          table_metadata:,
          registry:,
          mode: :record
        ).map(result)

        unless rows.size == 1
          raise Error, "Expected INSERT ... RETURNING * to return 1 row, got #{rows.size}"
        end

        rows.fetch(0)
      end

      private

      def resolve_adapter!
        resolved = @model.adapter
        return resolved unless resolved.nil?

        raise ConfigurationError, "adapter must be configured for #{@model.name || @model.inspect}"
      end

      def resolve_table_name!
        unless @model.respond_to?(:table_name)
          raise ConfigurationError, "table_name must be configured for #{@model.name || @model.inspect}"
        end

        resolved = @model.table_name
        if resolved.nil? || resolved.to_s.empty?
          raise ConfigurationError, "table_name must be configured for #{@model.name || @model.inspect}"
        end

        resolved.to_s
      end

      def resolve_schema_cache(adapter)
        SchemaCacheStore.explicit_for(@model) || SchemaCacheStore.for_adapter(adapter)
      end

      def normalize_attributes(attributes, kwargs)
        raw = if !attributes.equal?(UNSPECIFIED) && !kwargs.empty?
          raise ArgumentError, "Cannot pass both positional attributes and keyword arguments"
        elsif !attributes.equal?(UNSPECIFIED)
          unless attributes.is_a?(Hash)
            raise ArgumentError, "Expected a Hash of attributes, got #{attributes.class}"
          end

          attributes
        else
          kwargs
        end

        normalized = {}
        raw.each do |key, value|
          symbol = normalize_key!(key)
          if normalized.key?(symbol)
            raise ArgumentError, "Duplicate attribute key: #{symbol.inspect}"
          end

          normalized[symbol] = value
        end
        normalized
      end

      def normalize_key!(key)
        unless key.is_a?(Symbol) || key.is_a?(String)
          raise ArgumentError, "Attribute keys must be String or Symbol, got #{key.class}"
        end

        text = key.to_s
        if text.empty?
          raise ArgumentError, "Attribute keys cannot be empty"
        end

        text.to_sym
      end

      def prepare_values(attributes, table_metadata, registry)
        bound_values = {}
        attributes.each do |column_name, value|
          column = table_metadata.column(column_name)
          if column.nil?
            raise ArgumentError, "Unknown column #{column_name.inspect} for table #{table_metadata.qualified_name.inspect}"
          end

          validate_insertable_column!(column, table_metadata)

          codec = registry.for_column(column)
          coerced = cast_value(codec, value, column.name)
          bound_values[column.name] = Arel::BindValue.new(name: column.name.to_s, value: coerced, type: codec)
        end
        bound_values
      end

      def validate_insertable_column!(column, table_metadata)
        if column.generated?
          raise ArgumentError,
            "Cannot supply database-generated column #{column.name.inspect} on create! for table #{table_metadata.qualified_name.inspect}"
        end

        if column.identity == :always
          raise ArgumentError,
            "Cannot supply GENERATED ALWAYS AS IDENTITY column #{column.name.inspect} on create! for table #{table_metadata.qualified_name.inspect}"
        end
      end

      def cast_value(codec, value, field)
        return value unless codec.respond_to?(:cast)

        if accepts_field_keyword?(codec, :cast)
          codec.cast(value, field:)
        else
          codec.cast(value)
        end
      end

      def accepts_field_keyword?(codec, method_name)
        codec.method(method_name).parameters.any? do |type, param_name|
          type == :keyrest || ((type == :key || type == :keyreq) && param_name == :field)
        end
      end
    end
    private_constant :Inserter

    def adapter
      return @adapter if defined?(@adapter)
      return superclass.adapter if respond_to?(:superclass) && superclass.respond_to?(:adapter)

      nil
    end

    def adapter=(value)
      unless value.nil? || value.respond_to?(:execute)
        raise ArgumentError, "adapter must respond to #execute or be nil"
      end

      @adapter = value
    end

    def schema_cache
      explicit = SchemaCacheStore.explicit_for(self)
      return explicit unless explicit.nil?

      resolved_adapter = adapter
      return nil if resolved_adapter.nil?

      SchemaCacheStore.for_adapter(resolved_adapter)
    end

    def schema_cache=(value)
      unless value.nil? || value.respond_to?(:fetch)
        raise ArgumentError, "schema_cache must respond to #fetch or be nil"
      end

      @schema_cache = value
    end

    def type_registry
      if defined?(@type_registry)
        return @type_registry unless @type_registry.nil?

        return Types.default_registry
      end
      if respond_to?(:superclass) && superclass.respond_to?(:type_registry)
        return superclass.type_registry
      end

      Types.default_registry
    end

    def type_registry=(value)
      unless value.nil? || value.respond_to?(:for_column)
        raise ArgumentError, "type_registry must respond to #for_column or be nil"
      end

      @type_registry = value
    end

    def create!(attributes = UNSPECIFIED, **kwargs)
      Inserter.new(self).call(attributes, kwargs)
    end
  end
end
