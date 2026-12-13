# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/persistence/bulk_inserter"
require "value_record/persistence/deleter"
require "value_record/persistence/updater"
require "value_record/persistence/upserter"
require "value_record/record"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  module Persistence
    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    module SchemaCacheStore
      def self.for_adapter(adapter)
        return adapter.default_schema_cache if adapter.respond_to?(:default_schema_cache)

        Schema::Cache.for_adapter(adapter)
      end
    end
    private_constant :SchemaCacheStore

    class InsertTarget
      attr_reader :adapter, :table_name, :table, :registry, :locking_column

      def initialize(model, snapshot: nil)
        @model = model
        @adapter = model.adapter
        raise ConfigurationError, "adapter must be configured for #{model.name || model.inspect}" unless @adapter

        @table_name = model.table_name.to_s if model.respond_to?(:table_name)
        if @table_name.nil? || @table_name.empty?
          raise ConfigurationError, "table_name must be configured for #{model.name || model.inspect}"
        end

        @locking_column = model.locking_column
        @baseline = snapshot&.instance_variable_get(:@baseline)
        if snapshot && locking_column && @baseline&.fetch(locking_column, nil).nil?
          raise ArgumentError, "Missing baseline version for #{@model}"
        end

        @registry = model.type_registry
        @schema_cache = model.schema_cache || SchemaCacheStore.for_adapter(@adapter)
        @primary_key_override = primary_key_override(model)
        @table = @schema_cache.fetch(@table_name, primary_key: @primary_key_override)
        validate_locking_column! if locking_column
      end

      def column!(name)
        table.column(name) || raise(ArgumentError, "Unknown column #{name.inspect} for table #{table.qualified_name.inspect}")
      end

      def insert_codec!(name)
        column = column!(name)
        if column.generated?
          raise ArgumentError, "Cannot supply database-generated column #{name.inspect} for table #{table.qualified_name.inspect}"
        end
        if column.identity == :always
          raise ArgumentError, "Cannot supply GENERATED ALWAYS AS IDENTITY column #{name.inspect} for table #{table.qualified_name.inspect}"
        end
        Types.codec_for_model_column(@model, column, registry)
      end

      def mapper(mode)
        RowMapper.cached(model: @model, table_metadata: table, registry:, mode:)
      end

      def primary_key!
        table.primary_key || raise(MissingPrimaryKeyError, "Primary key is not defined for #{@model}")
      end

      def primary_key_not_unique?
        pk = table.primary_key
        return false unless pk

        table.view? || table.column(pk)&.unique == false
      end

      def with_single_row_guard(&block)
        return yield unless primary_key_not_unique?

        unless adapter.respond_to?(:transaction)
          raise ConfigurationError, "Single-row writes on a non-unique primary key require an adapter supporting #transaction"
        end

        adapter.transaction(requires_new: true, &block)
      end

      def snapshot_conditions
        pk = primary_key!
        id = @baseline&.fetch(pk, nil)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if id.nil?

        pk_bind = bind(pk, id, assignment: false)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if pk_bind.value.nil?

        where = {pk => pk_bind}
        if locking_column
          version = bind(locking_column, @baseline.fetch(locking_column), assignment: false)
          raise ArgumentError, "Missing baseline version for #{@model}" if version.value.nil?

          where[locking_column] = version
        end
        where
      end

      def execute_write(compiled, category:)
        execute_write_sql(compiled.sql, compiled.binds, category:)
      end

      def execute_write_sql(sql, binds, category:)
        adapter.execute(sql, binds, category:)
      rescue ConstraintViolation => error
        # PostgreSQL can include the failing row in the driver's exception.
        safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
        raise safe, cause: nil
      end

      def execute_write_and_map(compiled, category:, mode:, persisted: true)
        row_mapper = mapper(mode)
        if adapter.respond_to?(:execute_raw)
          adapter.execute_raw(compiled.sql, compiled.binds, category:, preparable: compiled.preparable?) do |pg_result|
            row_mapper.map_pg_result(pg_result, persisted:)
          rescue IncompleteRecordError
            raise unless mode == :record

            reload_table_mapper.map_pg_result(pg_result, persisted:)
          end
        else
          result = adapter.execute(compiled.sql, compiled.binds, category:)
          begin
            row_mapper.map(result, persisted:)
          rescue IncompleteRecordError
            raise unless mode == :record

            reload_table_mapper.map(result, persisted:)
          end
        end
      rescue ConstraintViolation => error
        # PostgreSQL can include the failing row in the driver's exception.
        safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
        raise safe, cause: nil
      end

      def reload_table_mapper
        @table = @schema_cache.reload(@table_name, primary_key: @primary_key_override)
        RowMapper.cached(model: @model, table_metadata: @table, registry:, mode: :record)
      end

      def raise_write_miss!(action, where)
        pk = primary_key!
        raise record_not_found(pk) unless where.key?(locking_column) && row_exists?(pk, where.fetch(pk))

        label = @model.name || @model.inspect
        raise StaleRecordError.new("Attempted to #{action} a stale #{label}",
          model: label, primary_key: pk, locking_column:)
      end

      def record_not_found(pk)
        label = @model.name || @model.inspect
        RecordNotFound.new("Couldn't find #{label} with primary key #{pk.inspect}", model: label, primary_key: pk)
      end

      def bind(name, value, assignment: true)
        codec = assignment ? insert_codec!(name) : Types.codec_for_model_column(@model, column!(name), registry)
        coerced, bind_type = Types.prepare_bind(codec, value, field: name)
        Arel::BindValue.new(name: name.is_a?(Symbol) ? name.name : name.to_s, value: coerced, type: bind_type)
      end

      private

      def primary_key_override(model)
        return nil unless model.respond_to?(:primary_key)
        if model.respond_to?(:primary_key_explicit?)
          return nil unless model.primary_key_explicit?

          return model.primary_key.nil? ? false : model.primary_key
        end

        pk = model.primary_key
        return nil if pk.nil? || pk == :id

        pk
      end

      def validate_locking_column!
        column = table.column(locking_column)
        return if column && %w[int2 int4 int8].include?(column.type_name) &&
          !column.primary_key? && !column.identity? && !column.generated?

        raise ConfigurationError, "Invalid locking column #{locking_column.inspect} for table #{table.qualified_name.inspect}"
      end

      def row_exists?(pk, pk_bind)
        relation = Arel::Table.new(table_name)
        predicate = relation[pk].eq(Arel::Nodes::BindParam.new(pk_bind))
        query = Arel::Compiler.compile(relation.project(1).where(predicate).take(1))
        !adapter.execute(query.sql, query.binds, category: :select).rows.empty?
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
        return true if codec.is_a?(Types::Codec) && (method_name == :cast || method_name == :deserialize || method_name == :serialize)

        codec.method(method_name).parameters.any? do |type, param_name|
          type == :keyrest || ((type == :key || type == :keyreq) && param_name == :field)
        end
      end
    end
    private_constant :InsertTarget

    class Inserter
      def initialize(model)
        @model = model
      end

      def call(attributes, kwargs)
        normalized = normalize_attributes(attributes, kwargs)
        target = InsertTarget.new(@model)
        bound_values = prepare_values(normalized, target)

        compiled = Arel::WriteCompiler.compile_insert(
          table: target.table_name,
          values: bound_values,
          returning: :*
        )
        rows = target.execute_write_and_map(compiled, category: :insert, mode: :record)

        unless rows.size == 1
          raise Error, "Expected INSERT ... RETURNING * to return 1 row, got #{rows.size}"
        end

        rows.fetch(0)
      end

      private

      def normalize_attributes(attributes, kwargs)
        raw = if !attributes.equal?(UNSPECIFIED) && !kwargs.empty?
          raise ArgumentError, "Cannot pass both positional attributes and keyword arguments"
        elsif attributes.equal?(UNSPECIFIED)
          kwargs
        else
          attributes
        end
        InsertAttributes.normalize(raw)
      end

      def prepare_values(attributes, target)
        attributes.to_h do |name, value|
          [name, target.bind(name, value)]
        end
      end
    end
    private_constant :Inserter

    module InsertAttributes
      def self.normalize(row)
        raise ArgumentError, "Expected a Hash of attributes, got #{row.class}" unless row.is_a?(Hash)

        normalized = {}
        row.each do |key, value|
          name = normalize_key!(key)
          raise ArgumentError, "Duplicate attribute key: #{name.inspect}" if normalized.key?(name)

          normalized[name] = value
        end
        normalized
      end

      def self.normalize_key!(key)
        unless key.is_a?(Symbol) || key.is_a?(String)
          raise ArgumentError, "Attribute keys must be String or Symbol, got #{key.class}"
        end
        raise ArgumentError, "Attribute keys cannot be empty" if key.empty?

        key.to_sym
      end
    end
    private_constant :InsertAttributes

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
      return @schema_cache if defined?(@schema_cache) && !@schema_cache.nil?

      if defined?(@adapter)
        return nil if @adapter.nil?

        return SchemaCacheStore.for_adapter(@adapter)
      end

      if respond_to?(:superclass) && superclass.respond_to?(:schema_cache)
        return superclass.schema_cache
      end

      nil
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

    # Enable version checks on snapshot updates and deletes. Pass true for
    # :lock_version, an integer column name, or false or nil to disable checks.
    # Key-only updates increment the version. Key-only deletes match only the key.
    def optimistic_locking(column = true)
      self.locking_column = case column
      when true then :lock_version
      when false, nil then nil
      else column
      end
    end

    def optimistic_locking?
      !locking_column.nil?
    end

    def locking_column(name = UNSPECIFIED)
      return self.locking_column = name unless name.equal?(UNSPECIFIED)
      return @locking_column if defined?(@locking_column)
      return superclass.locking_column if respond_to?(:superclass) && superclass.respond_to?(:locking_column)

      nil
    end

    def locking_column=(name)
      valid_name = (name.is_a?(String) || name.is_a?(Symbol)) && /\A[[:alpha:]_][[:alnum:]_$]*\z/.match?(name)
      unless name.nil? || valid_name
        raise ArgumentError, "locking_column must be a column name or nil"
      end

      @locking_column = name&.to_sym
    end

    def create!(attributes = UNSPECIFIED, **kwargs)
      Inserter.new(self).call(attributes, kwargs)
    end

    # With locking enabled, update!(record) checks the original version.
    # update!(id, attrs) has no baseline. It increments the version in PostgreSQL
    # in the same statement so older snapshots become stale.
    # Both forms reject explicit changes to the locking column.
    def update!(target, attributes = UNSPECIFIED, **kwargs)
      Updater.new(self).call(target, attributes, kwargs)
    end

    # Delete one row by primary key or persisted snapshot without callbacks or implicit cascades.
    # With locking enabled, delete!(record) checks the original version.
    # delete!(id) has no baseline and deletes by primary key alone.
    # Returns a deeply frozen, unpersisted snapshot of the deleted row from RETURNING *.
    def delete!(target)
      Deleter.new(self).call(target)
    end

    def update_all(...)
      all.update_all(...)
    end

    def delete_all(...)
      all.delete_all(...)
    end

    # Skip rows that conflict with a unique constraint. All rows must have the
    # same columns. PostgreSQL supplies defaults for omitted columns.
    # batch_size can reduce the number of rows per statement. Multiple
    # statements share one transaction, including one DEFAULT VALUES per {}.
    #
    # BulkInsertResult#rows contains frozen hashes with typed values and
    # symbol keys for a column name or list. By default, return the primary
    # key if present. Use true or :* for persisted snapshots. Use false or []
    # to omit RETURNING. The count always includes only rows inserted.
    def insert_all(rows, returning: nil, batch_size: nil)
      BulkInserter.new(self).call(rows, returning:, batch_size:, skip_duplicates: true)
    end

    # Like insert_all, but a conflict raises and rolls back all batches.
    def insert_all!(rows, returning: nil, batch_size: nil)
      BulkInserter.new(self).call(rows, returning:, batch_size:, skip_duplicates: false)
    end

    # Insert rows or update bounded writable columns on conflict with an explicit
    # non-partial, non-expression unique constraint or unique index (unique_by:).
    # Timestamp and version policy on conflict update:
    # - created_at is always preserved (excluded by default and rejected in update_only:).
    # - updated_at is updated from EXCLUDED when supplied in rows and permitted by update_only:, and left untouched otherwise.
    # - lock_version (integer column, if present) always increments ("table"."lock_version" + 1) and is rejected in update_only:.
    def upsert_all(rows, unique_by:, update_only: nil, returning: nil, batch_size: nil)
      Upserter.new(self).call(rows, unique_by:, update_only:, returning:, batch_size:)
    end
  end
end
