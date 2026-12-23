# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/persistence/bulk_inserter"
require "value_record/persistence/deleter"
require "value_record/persistence/updater"
require "value_record/persistence/upserter"
require "value_record/querying"
require "value_record/record"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/types"
require "value_record/write_support"

module ValueRecord
  module Persistence
    include ModelConfiguration

    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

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
        @snapshot = snapshot
        @registry = model.type_registry
        @schema_cache = model.schema_cache || Schema::Cache.for_adapter(@adapter)
        @primary_key_override = primary_key_override(model)
        if snapshot && locking_column && snapshot.send(:baseline_fetch_or_nil, locking_column).nil?
          # Diagnose nullable columns on loaded rows without querying for incomplete snapshots.
          unless snapshot.send(:baseline_key?, locking_column) && @schema_cache.respond_to?(:cached?) &&
              @schema_cache.cached?(@table_name, primary_key: @primary_key_override)
            raise ArgumentError, "Missing baseline version for #{@model}. " \
              "Optimistic locking requires a NOT NULL integer column for #{locking_column.inspect}."
          end
        end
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
        id = @snapshot&.send(:baseline_fetch_or_nil, pk)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if id.nil?

        pk_bind = bind(pk, id, assignment: false)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if pk_bind.value.nil?

        where = {pk => pk_bind}
        if locking_column
          raise ArgumentError, "Missing baseline version for #{@model}" unless @snapshot&.send(:baseline_key?, locking_column)

          version = bind(locking_column, @snapshot.send(:baseline_value, locking_column), assignment: false)
          raise ArgumentError, "Missing baseline version for #{@model}" if version.value.nil?

          where[locking_column] = version
        end
        where
      end

      def execute_single_write(compiled, category:, persisted: true)
        with_single_row_guard do
          rows = execute_write_and_map(compiled, category:, mode: :record, persisted:)
          if rows.size > 1
            raise Error, "Expected #{category.to_s.upcase} ... RETURNING * to return 1 row, got #{rows.size}"
          end
          rows
        end
      end

      def execute_write_sql(sql, binds, category:)
        adapter.execute(sql, binds, category:)
      rescue ConstraintViolation => error
        WriteSupport.raise_constraint_violation(error)
      end

      def execute_write_and_map(compiled, category:, mode:, persisted: true)
        row_mapper = mapper(mode)
        row_mapper.validate_record_codecs! if mode == :record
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
        WriteSupport.raise_constraint_violation(error)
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
        return if column && !column.nullable? && %w[int2 int4 int8].include?(column.type_name) &&
          !column.primary_key? && !column.identity? && !column.generated?

        raise ConfigurationError, "Invalid locking column #{locking_column.inspect} for table #{table.qualified_name.inspect}. " \
          "Optimistic locking requires a writable NOT NULL integer column outside the primary key."
      end

      def row_exists?(pk, pk_bind)
        relation = Arel::Table.new(table_name)
        predicate = relation[pk].eq(Arel::Nodes::BindParam.new(pk_bind))
        query = Arel::Compiler.compile(relation.project(1).where(predicate).take(1))
        !adapter.execute(query.sql, query.binds, category: :select).rows.empty?
      end
    end
    private_constant :InsertTarget

    class WriteModelPlan
      TEMPLATE_LIMIT = 64
      InsertTemplate = Data.define(:sql, :cols, :codecs)
      UpdateTemplate = Data.define(:sql, :cols, :codecs)
      private_constant :TEMPLATE_LIMIT, :InsertTemplate, :UpdateTemplate

      attr_reader :model, :table_name, :metadata, :registry, :explicit_types, :locking_column,
        :schema_cache, :pk_override,
        :mapper, :pk, :pk_codec, :lock_codec, :pk_not_unique, :delete_by_pk_sql, :delete_by_pk_and_lock_sql

      def initialize(model:, table_name:, metadata:, registry:, explicit_types:, locking_column:, schema_cache:, pk_override:)
        @model = model
        @table_name = table_name
        @metadata = metadata
        @registry = registry
        @explicit_types = explicit_types
        @locking_column = locking_column
        @schema_cache = schema_cache
        @pk_override = pk_override
        validate_locking_column! if locking_column

        @mapper = RowMapper.cached(model:, table_metadata: metadata, registry:, mode: :record)
        @mapper.validate_record_codecs!
        @pk = metadata.primary_key
        @pk_not_unique = @pk ? (metadata.view? || metadata.column(@pk)&.unique == false) : false
        @pk_codec = @pk ? Types.codec_for_model_column(model, metadata.column(@pk), registry) : nil
        @lock_codec = locking_column ? Types.codec_for_model_column(model, metadata.column(locking_column), registry) : nil
        @pk_template_safe = !@pk.nil? && !@pk_codec.nil? &&
          !@pk_codec.respond_to?(:unboundable?) &&
          (@lock_codec.nil? || !@lock_codec.respond_to?(:unboundable?))

        @quoter = Arel::Quoter.default
        @quoted_table = @quoter.quote_table_name(table_name)
        @insert_codecs = {}
        @insert_templates = {}
        @last_insert_template = nil
        @update_templates = {}
        @last_update_template = nil
        @mutex = Mutex.new

        if @pk_template_safe
          qpk = quote_col(@pk)
          @delete_by_pk_sql = "DELETE FROM #{@quoted_table} WHERE #{@quoted_table}.#{qpk} = $1 RETURNING *".freeze
          if locking_column
            qlock = quote_col(locking_column)
            @delete_by_pk_and_lock_sql = "DELETE FROM #{@quoted_table} WHERE #{@quoted_table}.#{qpk} = $1 AND #{@quoted_table}.#{qlock} = $2 RETURNING *".freeze
          end
        end
      end

      def pk_template_safe?
        @pk_template_safe
      end

      def match_insert_template(hash)
        tmpl = @last_insert_template
        return tmpl if tmpl && hash_matches_cols?(hash, tmpl.cols)

        keys = hash.keys
        return nil unless keys.all? { |k| k.is_a?(Symbol) && !k.empty? }

        cached = @mutex.synchronize { @insert_templates[keys] }
        if cached
          @last_insert_template = cached
          return cached
        end

        build_insert_template(keys)
      end

      def match_update_template(changes_hash)
        tmpl = @last_update_template
        return tmpl if tmpl && hash_matches_cols?(changes_hash, tmpl.cols)

        keys = changes_hash.keys
        cached = @mutex.synchronize { @update_templates[keys] }
        if cached
          @last_update_template = cached
          return cached
        end

        build_update_template(keys)
      end

      def execute_insert(adapter, sql, binds)
        row = execute_raw_single(adapter, sql, binds, category: :insert, persisted: true)
        if row.nil?
          raise StatementError, "Expected INSERT ... RETURNING * to return 1 row, got 0. " \
            "Check for a BEFORE INSERT trigger, INSTEAD OF trigger, or rule that suppressed or redirected the insert. " \
            "Side effects may have committed unless create! ran inside a transaction."
        end

        row
      end

      def execute_single_write(adapter, sql, binds, category:, persisted: true)
        if @pk_not_unique
          unless adapter.respond_to?(:transaction)
            raise ConfigurationError, "Single-row writes on a non-unique primary key require an adapter supporting #transaction"
          end

          adapter.transaction(requires_new: true) do
            execute_raw_single(adapter, sql, binds, category:, persisted:)
          end
        else
          execute_raw_single(adapter, sql, binds, category:, persisted:)
        end
      end

      private

      def execute_raw_single(adapter, sql, binds, category:, persisted:)
        mapper = @mapper
        adapter.execute_raw(sql, binds, category:, preparable: true) do |pg_result|
          mapper.map_pg_single_returning(pg_result, category:, persisted:)
        rescue IncompleteRecordError
          fresh = @schema_cache.reload(@table_name, primary_key: @pk_override)
          RowMapper.cached(model: @model, table_metadata: fresh, registry: @registry, mode: :record)
            .map_pg_single_returning(pg_result, category:, persisted:)
        end
      rescue ConstraintViolation => error
        WriteSupport.raise_constraint_violation(error)
      end

      def hash_matches_cols?(hash, cols)
        return false unless hash.size == cols.length

        i = 0
        hash.each_key do |k|
          return false unless k.equal?(cols[i])

          i += 1
        end
        true
      end

      def build_insert_template(keys)
        frozen_keys = keys.dup.freeze
        codecs = frozen_keys.map { |name| insert_codec!(name) }.freeze
        sql = +"INSERT INTO " << @quoted_table << " ("
        i = 0
        len = frozen_keys.length
        while i < len
          sql << ", " unless i == 0
          sql << quote_col(frozen_keys[i])
          i += 1
        end
        sql << ") VALUES ("
        i = 0
        while i < len
          sql << ", " unless i == 0
          sql << "$#{i + 1}"
          i += 1
        end
        sql << ") RETURNING *"
        tmpl = InsertTemplate.new(sql: sql.freeze, cols: frozen_keys, codecs:)
        @mutex.synchronize do
          @insert_templates.clear if @insert_templates.size >= TEMPLATE_LIMIT
          @insert_templates[frozen_keys] = tmpl
        end
        @last_insert_template = tmpl
      end

      def build_update_template(keys)
        frozen_keys = keys.dup.freeze
        codecs = frozen_keys.map { |name| insert_codec!(name) }.freeze
        sql = +"UPDATE " << @quoted_table << " SET "
        idx = 0
        i = 0
        len = frozen_keys.length
        while i < len
          sql << ", " unless i == 0
          idx += 1
          sql << quote_col(frozen_keys[i]) << " = $" << idx.to_s
          i += 1
        end
        if @locking_column
          idx += 1
          sql << ", " << quote_col(@locking_column) << " = $" << idx.to_s
        end
        idx += 1
        sql << " WHERE " << @quoted_table << "." << quote_col(@pk) << " = $" << idx.to_s
        if @locking_column
          idx += 1
          sql << " AND " << @quoted_table << "." << quote_col(@locking_column) << " = $" << idx.to_s
        end
        sql << " RETURNING *"
        tmpl = UpdateTemplate.new(sql: sql.freeze, cols: frozen_keys, codecs:)
        @mutex.synchronize do
          @update_templates.clear if @update_templates.size >= TEMPLATE_LIMIT
          @update_templates[frozen_keys] = tmpl
        end
        @last_update_template = tmpl
      end

      def insert_codec!(name)
        cached = @mutex.synchronize { @insert_codecs[name] }
        return cached if cached

        column = @metadata.column(name) ||
          raise(ArgumentError, "Unknown column #{name.inspect} for table #{@metadata.qualified_name.inspect}")
        if column.generated?
          raise ArgumentError, "Cannot supply database-generated column #{name.inspect} for table #{@metadata.qualified_name.inspect}"
        end
        if column.identity == :always
          raise ArgumentError, "Cannot supply GENERATED ALWAYS AS IDENTITY column #{name.inspect} for table #{@metadata.qualified_name.inspect}"
        end
        codec = Types.codec_for_model_column(@model, column, @registry)
        @mutex.synchronize { @insert_codecs[name] = codec }
      end

      def quote_col(name)
        str = name.is_a?(Symbol) ? name.name : name.to_s
        quoted = @quoter.quote_column_name(str)
        (str == "*" && quoted == "*") ? '"*"' : quoted
      end

      def validate_locking_column!
        column = @metadata.column(@locking_column)
        return if column && !column.nullable? && %w[int2 int4 int8].include?(column.type_name) &&
          !column.primary_key? && !column.identity? && !column.generated?

        raise ConfigurationError, "Invalid locking column #{@locking_column.inspect} for table #{@metadata.qualified_name.inspect}. " \
          "Optimistic locking requires a writable NOT NULL integer column outside the primary key."
      end
    end
    private_constant :WriteModelPlan

    class Inserter
      def initialize(model)
        @model = model
      end

      def call(attributes, kwargs)
        normalized = InsertAttributes.from_arguments(attributes, kwargs)
        target = InsertTarget.new(@model)
        bound_values = prepare_values(normalized, target)

        compiled = Arel::WriteCompiler.compile_insert(
          table: target.table_name,
          values: bound_values,
          returning: :*
        )
        rows = target.execute_write_and_map(compiled, category: :insert, mode: :record)

        if rows.empty?
          raise StatementError, "Expected INSERT ... RETURNING * to return 1 row, got 0. " \
            "Check for a BEFORE INSERT trigger, INSTEAD OF trigger, or rule that suppressed or redirected the insert. " \
            "Side effects may have committed unless create! ran inside a transaction."
        end
        raise Error, "Expected INSERT ... RETURNING * to return 1 row, got #{rows.size}" if rows.size > 1

        rows.fetch(0)
      end

      private

      def prepare_values(attributes, target)
        attributes.to_h do |name, value|
          [name, target.bind(name, value)]
        end
      end
    end
    private_constant :Inserter

    module InsertAttributes
      def self.from_arguments(attributes, kwargs)
        normalize(WriteSupport.attributes(attributes, kwargs, UNSPECIFIED))
      end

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
      raw = if attributes.equal?(UNSPECIFIED)
        kwargs
      elsif kwargs.empty? && attributes.is_a?(Hash)
        attributes
      end

      if raw && !raw.empty? && (current_adapter = adapter) && current_adapter.respond_to?(:execute_raw)
        plan = resolve_write_model_plan(current_adapter)
        if plan && (tmpl = plan.match_insert_template(raw))
          cols = tmpl.cols
          codecs = tmpl.codecs
          len = cols.length
          binds = Array.new(len)
          i = 0
          while i < len
            col = cols[i]
            binds[i] = Types.serialize_once(codecs[i], raw[col], field: col)
            i += 1
          end
          return plan.execute_insert(current_adapter, tmpl.sql, binds)
        end
      end

      Inserter.new(self).call(attributes, kwargs)
    end

    # With locking enabled, update!(record) checks the original version.
    # update!(id, attrs) has no baseline. It increments the version in PostgreSQL
    # in the same statement so older snapshots become stale.
    # Both forms reject explicit changes to the locking column.
    def update!(target, attributes = UNSPECIFIED, **kwargs)
      if attributes.equal?(UNSPECIFIED) && kwargs.empty? && target.instance_of?(self)
        return fast_update_snapshot(target)
      end

      Updater.new(self).call(target, attributes, kwargs)
    end

    # Delete one row by primary key or persisted snapshot without callbacks or implicit cascades.
    # With locking enabled, delete!(record) checks the original version.
    # delete!(id) has no baseline and deletes by primary key alone.
    # Returns a deeply frozen, unpersisted snapshot of the deleted row from RETURNING *.
    def delete!(target)
      if target.instance_of?(self) && (current_adapter = adapter) && current_adapter.respond_to?(:execute_raw)
        return fast_delete_snapshot(target, current_adapter)
      end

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

    private

    def resolve_write_model_plan(current_adapter)
      tname = respond_to?(:table_name) ? table_name.to_s : nil
      return nil if tname.nil? || tname.empty?

      cache = schema_cache || Schema::Cache.for_adapter(current_adapter)
      pk_override = write_primary_key_override
      metadata = cache.fetch(tname, primary_key: pk_override)
      registry = type_registry
      explicit_types = respond_to?(:explicit_attribute_types) ? explicit_attribute_types : nil
      lock_col = locking_column

      cached = @write_model_plan if defined?(@write_model_plan)
      if cached && cached.metadata.equal?(metadata) && cached.registry.equal?(registry) &&
          cached.explicit_types.equal?(explicit_types) && cached.locking_column == lock_col &&
          cached.table_name == tname && cached.schema_cache.equal?(cache) && cached.pk_override == pk_override
        return cached
      end

      plan = WriteModelPlan.new(
        model: self,
        table_name: tname,
        metadata:,
        registry:,
        explicit_types:,
        locking_column: lock_col,
        schema_cache: cache,
        pk_override:
      )
      @write_model_plan = plan
    end

    def write_primary_key_override
      return nil unless respond_to?(:primary_key)
      if respond_to?(:primary_key_explicit?)
        return nil unless primary_key_explicit?

        return primary_key.nil? ? false : primary_key
      end

      pk = primary_key
      return nil if pk.nil? || pk == :id

      pk
    end

    def fast_update_snapshot(record)
      raise RecordNotPersistedError, "cannot update an unsaved #{self}" unless record.persisted?

      record_changes = record.changes
      return send(:rebaseline_unchanged, record) if record_changes.empty?

      lock_col = locking_column
      if lock_col && record_changes.key?(lock_col)
        raise ArgumentError, "Cannot change locking column #{lock_col.inspect} on #{self}"
      end
      raise MissingPrimaryKeyError, "Primary key is not defined for #{self}" unless primary_key

      current_adapter = adapter
      return Updater.new(self).call(record) unless current_adapter&.respond_to?(:execute_raw)

      return Updater.new(self).call(record) if lock_col && record.send(:baseline_fetch_or_nil, lock_col).nil?

      plan = resolve_write_model_plan(current_adapter)
      return Updater.new(self).call(record) unless plan&.pk_template_safe?

      pk = plan.pk
      raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on #{self}" if record_changes.key?(pk)

      id = record.send(:baseline_fetch_or_nil, pk)
      raise MissingPrimaryKeyError, "Missing primary key for #{self}" if id.nil?

      pk_serialized = Types.serialize_once(plan.pk_codec, id, field: pk)
      raise MissingPrimaryKeyError, "Missing primary key for #{self}" if pk_serialized.nil?

      tmpl = plan.match_update_template(record_changes)
      cols = tmpl.cols
      codecs = tmpl.codecs
      len = cols.length
      binds = Array.new(len + (lock_col ? 3 : 1))
      i = 0
      while i < len
        col = cols[i]
        binds[i] = Types.serialize_once(codecs[i], record_changes[col][1], field: col)
        i += 1
      end
      if lock_col
        base_ver = record.send(:baseline_value, lock_col)
        ver_serialized = Types.serialize_once(plan.lock_codec, base_ver, field: lock_col)
        raise ArgumentError, "Missing baseline version for #{self}" if ver_serialized.nil?

        next_ver = Integer(ver_serialized.to_s, 10) + 1
        binds[len] = Types.serialize_once(plan.lock_codec, next_ver, field: lock_col)
        binds[len + 1] = pk_serialized
        binds[len + 2] = ver_serialized
      else
        binds[len] = pk_serialized
      end

      row = plan.execute_single_write(current_adapter, tmpl.sql, binds, category: :update)
      if row.nil?
        write_target = InsertTarget.new(self, snapshot: record)
        write_target.raise_write_miss!(:update, write_target.snapshot_conditions)
      end

      row.instance_of?(self) ? row : send(:from_write_row, record, row.to_h)
    end

    def fast_delete_snapshot(record, current_adapter)
      raise RecordNotPersistedError, "cannot delete an unsaved #{self}" unless record.persisted?
      if respond_to?(:primary_key) && primary_key.nil?
        raise MissingPrimaryKeyError, "Primary key is not defined for #{self}"
      end

      lock_col = locking_column
      return Deleter.new(self).call(record) if lock_col && record.send(:baseline_fetch_or_nil, lock_col).nil?

      plan = resolve_write_model_plan(current_adapter)
      return Deleter.new(self).call(record) unless plan&.pk_template_safe?

      pk = plan.pk
      id = record.send(:baseline_fetch_or_nil, pk)
      raise MissingPrimaryKeyError, "Missing primary key for #{self}" if id.nil?

      pk_serialized = Types.serialize_once(plan.pk_codec, id, field: pk)
      raise MissingPrimaryKeyError, "Missing primary key for #{self}" if pk_serialized.nil?

      if lock_col
        base_ver = record.send(:baseline_value, lock_col)
        ver_serialized = Types.serialize_once(plan.lock_codec, base_ver, field: lock_col)
        raise ArgumentError, "Missing baseline version for #{self}" if ver_serialized.nil?

        sql = plan.delete_by_pk_and_lock_sql
        binds = [pk_serialized, ver_serialized]
      else
        sql = plan.delete_by_pk_sql
        binds = [pk_serialized]
      end

      row = plan.execute_single_write(current_adapter, sql, binds, category: :delete, persisted: false)
      if row.nil?
        write_target = InsertTarget.new(self, snapshot: record)
        write_target.raise_write_miss!(:delete, write_target.snapshot_conditions)
      end

      row
    end
  end
end
