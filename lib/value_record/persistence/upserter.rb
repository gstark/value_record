# frozen_string_literal: true

module ValueRecord
  module Persistence
    class Upserter
      MAX_PARAMETERS = BulkInserter::MAX_PARAMETERS
      INTEGER_TYPE_NAMES = %w[int2 int4 int8].freeze

      IndexInfo = Data.define(
        :index_name, :constraint_name, :unique, :primary, :valid,
        :partial, :expression, :deferrable, :columns
      )

      ConflictTarget = Data.define(:columns, :constraint_name)

      module IndexCatalog
        CATALOG_SQL = <<~SQL
          SELECT
            i.relname AS index_name,
            idx.indisunique AS is_unique,
            idx.indisprimary AS is_primary,
            idx.indisvalid AS is_valid,
            idx.indisready AS is_ready,
            idx.indpred IS NOT NULL AS is_partial,
            idx.indexprs IS NOT NULL AS has_expressions,
            con.conname AS constraint_name,
            con.condeferrable AS is_deferrable,
            k.attnum AS key_attnum,
            a.attname AS column_name
          FROM pg_catalog.pg_class c
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_catalog.pg_index idx ON idx.indrelid = c.oid
          JOIN pg_catalog.pg_class i ON i.oid = idx.indexrelid
          LEFT JOIN pg_catalog.pg_constraint con
            ON con.conrelid = c.oid
           AND con.conindid = idx.indexrelid
           AND con.contype IN ('p', 'u')
          LEFT JOIN LATERAL pg_catalog.unnest(idx.indkey::int2[]) WITH ORDINALITY AS k(attnum, ordinality)
            ON k.ordinality <= idx.indnkeyatts
          LEFT JOIN pg_catalog.pg_attribute a
            ON a.attrelid = c.oid AND a.attnum = k.attnum AND NOT a.attisdropped
          WHERE n.nspname = $1::text
            AND c.relname = $2::text
          ORDER BY i.relname, k.ordinality
        SQL

        private_constant :CATALOG_SQL

        @caches = ObjectSpace::WeakKeyMap.new
        @mutex = Mutex.new

        def self.fetch(adapter, table)
          fetch_with_hit(adapter, table).first
        end

        def self.fetch_with_hit(adapter, table)
          token = table.cache_token
          cached = @mutex.synchronize do
            entry = @caches[adapter]
            entry&.[](token)
          end
          return [cached, true] unless cached.nil?

          [reload(adapter, table), false]
        end

        def self.reload(adapter, table)
          token = table.cache_token
          indexes = introspect(adapter, table)
          @mutex.synchronize do
            entry = @caches[adapter] ||= ObjectSpace::WeakKeyMap.new
            entry[token] = indexes
          end
          indexes
        end

        def self.invalidate(adapter, table)
          token = table.cache_token
          @mutex.synchronize do
            entry = @caches[adapter]
            entry&.delete(token)
          end
          nil
        end

        def self.introspect(adapter, table)
          rows = adapter.execute(
            CATALOG_SQL,
            [table.schema, table.name],
            category: :schema,
            schema: true
          ).hashes

          rows.group_by { |row| row["index_name"] }.map do |index_name, group|
            first = group.first
            attnums = group.map { |row| row["key_attnum"] }
            columns = group.map { |row| row["column_name"]&.to_sym }.freeze
            expression = first["has_expressions"] || attnums.any? { |n| n.nil? || n.zero? }
            IndexInfo.new(
              index_name: -index_name,
              constraint_name: first["constraint_name"] ? -first["constraint_name"] : nil,
              unique: first["is_unique"] == true,
              primary: first["is_primary"] == true,
              valid: first["is_valid"] == true && first["is_ready"] == true,
              partial: first["is_partial"] == true,
              expression:,
              deferrable: first["is_deferrable"] == true,
              columns:
            )
          end.freeze
        end
        private_class_method :introspect
      end

      private_constant :MAX_PARAMETERS, :INTEGER_TYPE_NAMES, :IndexInfo, :ConflictTarget, :IndexCatalog

      def initialize(model)
        @model = model
      end

      def call(rows, unique_by:, update_only:, returning:, batch_size:)
        raise ArgumentError, "Expected an Array of rows" unless rows.is_a?(Array)
        if !batch_size.nil? && !(batch_size.is_a?(Integer) && batch_size.positive?)
          raise ArgumentError, "batch_size must be a positive Integer"
        end
        unique_spec = normalize_unique_by(unique_by)
        explicit_updates = normalize_update_only(update_only)
        return BulkInsertResult.new(0, [].freeze) if rows.empty?

        values = normalize_rows(rows)
        @target = InsertTarget.new(@model)
        @quoter = Arel::Quoter.default
        @conflict_target = resolve_conflict_target(unique_spec)
        codecs = @columns.to_h { |name| [name, @target.insert_codec!(name)] }
        @update_columns = resolve_update_columns(explicit_updates)
        @returning = returning_columns(returning)
        serialize_rows!(values, codecs)
        validate_unique_conflict_keys!(values)

        limit = MAX_PARAMETERS / @columns.size
        size = batch_size ? [batch_size, limit].min : limit
        return upsert_batches(values, size) if values.size <= size

        @target.adapter.transaction { upsert_batches(values, size) }
      end

      private

      def normalize_unique_by(unique_by)
        case unique_by
        when Symbol, String
          raise ArgumentError, "unique_by cannot be empty" if unique_by.empty?

          unique_by
        when Array
          raise ArgumentError, "unique_by cannot be empty" if unique_by.empty?

          names = unique_by.map { |key| InsertAttributes.normalize_key!(key) }
          raise ArgumentError, "Duplicate column in unique_by" unless names.uniq.size == names.size

          names
        else
          raise ArgumentError, "unique_by must be a constraint/index name or a non-empty Array of columns"
        end
      end

      def normalize_update_only(update_only)
        return nil if update_only.nil?

        keys = update_only.is_a?(Array) ? update_only : [update_only]
        raise ArgumentError, "update_only cannot be empty" if keys.empty?

        names = keys.map { |key| InsertAttributes.normalize_key!(key) }
        raise ArgumentError, "Duplicate column in update_only" unless names.uniq.size == names.size

        names
      end

      def normalize_rows(rows)
        rows.map.with_index do |row, i|
          attributes = InsertAttributes.normalize(row)
          @columns = attributes.keys if i.zero?
          unless attributes.size == @columns.size && @columns.all? { |name| attributes.key?(name) }
            missing = @columns - attributes.keys
            extra = attributes.keys - @columns
            raise ArgumentError, "Inconsistent columns in row #{i + 1} (missing: #{missing.inspect}, extra: #{extra.inspect})"
          end
          attributes
        end
      end

      def resolve_conflict_target(unique_spec)
        indexes, from_cache = IndexCatalog.fetch_with_hit(@target.adapter, @target.table)
        resolve_conflict_target_from(unique_spec, indexes)
      rescue ArgumentError
        raise unless from_cache

        fresh = IndexCatalog.reload(@target.adapter, @target.table)
        raise if fresh == indexes

        resolve_conflict_target_from(unique_spec, fresh)
      end

      def resolve_conflict_target_from(unique_spec, indexes)
        if unique_spec.is_a?(Array)
          resolve_column_list_target(unique_spec, indexes)
        else
          resolve_named_or_single_column_target(unique_spec, indexes)
        end
      end

      def resolve_named_or_single_column_target(unique_by, indexes)
        name_str = unique_by.to_s
        name_sym = unique_by.to_sym
        name_matches = indexes.select { |idx| idx.constraint_name == name_str || idx.index_name == name_str }
        column_matches = @target.table.column(name_sym) ? matching_column_indexes([name_sym], indexes) : []

        if name_matches.size > 1
          raise ArgumentError, "Ambiguous unique_by #{unique_by.inspect} for table #{@target.table.qualified_name.inspect}"
        end

        if name_matches.size == 1
          matched = name_matches.first
          other_column_matches = column_matches.reject { |idx| idx.index_name == matched.index_name }
          if other_column_matches.any?(&:unique)
            raise ArgumentError,
              "Ambiguous unique_by #{unique_by.inspect} for table #{@target.table.qualified_name.inspect}: " \
              "matches both index/constraint #{matched.index_name.inspect} and column #{name_sym.inspect}"
          end

          validate_index!(matched)
          constraint_name = (matched.constraint_name == name_str) ? matched.constraint_name : nil
          return ConflictTarget.new(columns: matched.columns, constraint_name:)
        end

        return resolve_matched_column_indexes(column_matches, unique_by) unless column_matches.empty?

        raise ArgumentError,
          "Unknown unique constraint, unique index, or unique column #{unique_by.inspect} " \
          "for table #{@target.table.qualified_name.inspect}"
      end

      def resolve_column_list_target(columns, indexes)
        columns.each { |name| @target.column!(name) }
        matches = matching_column_indexes(columns, indexes)
        resolve_matched_column_indexes(matches, columns)
      end

      def matching_column_indexes(columns, indexes)
        sorted = columns.sort
        indexes.select { |idx| !idx.expression && idx.columns.size == columns.size && idx.columns.sort == sorted }
      end

      def resolve_matched_column_indexes(matches, raw_target)
        unique_matches = matches.select(&:unique)
        usable = unique_matches.find { |idx| !idx.partial && !idx.expression && !idx.deferrable && idx.valid }
        return ConflictTarget.new(columns: usable.columns, constraint_name: nil) if usable

        if (rejected = unique_matches.first)
          validate_index!(rejected)
        end

        raise ArgumentError,
          "No unique constraint or index found for #{raw_target.inspect} on table #{@target.table.qualified_name.inspect}"
      end

      def validate_index!(index)
        table_name = @target.table.qualified_name.inspect
        unless index.unique
          raise ArgumentError, "Index #{index.index_name.inspect} on table #{table_name} is not unique"
        end
        if index.partial
          raise ArgumentError, "Partial unique index #{index.index_name.inspect} on table #{table_name} is not supported for upsert_all"
        end
        if index.expression
          raise ArgumentError, "Expression unique index #{index.index_name.inspect} on table #{table_name} is not supported for upsert_all"
        end
        if index.deferrable
          raise ArgumentError, "Deferrable unique constraint #{index.constraint_name.inspect} on table #{table_name} is not supported for upsert_all"
        end
        unless index.valid
          raise ArgumentError, "Invalid unique index #{index.index_name.inspect} on table #{table_name} cannot be used for upsert_all"
        end
      end

      def resolve_update_columns(explicit_updates)
        if explicit_updates.nil?
          writable = @columns.reject { |name| protected_column?(name) }
          if writable.empty?
            raise ArgumentError,
              "No writable columns to update on conflict for table #{@target.table.qualified_name.inspect}"
          end
          return writable
        end

        explicit_updates.each do |name|
          column = @target.column!(name)
          validate_writable_column!(column)
          unless @columns.include?(name)
            raise ArgumentError, "update_only column #{name.inspect} must be present in rows"
          end
        end
      end

      def protected_column?(name)
        column = @target.table.column(name)
        return true if column.nil?
        return true if column.generated? || column.identity? || column.primary_key?
        return true if @conflict_target.columns.include?(name)
        return true if name == :created_at
        return true if name == version_column_name && increment_lock_version?

        false
      end

      def validate_writable_column!(column)
        name = column.name
        table_name = @target.table.qualified_name.inspect
        if column.generated?
          raise ArgumentError, "Cannot update generated column #{name.inspect} on table #{table_name}"
        end
        if column.primary_key? && column.identity?
          raise ArgumentError, "Cannot update primary key / identity column #{name.inspect} on table #{table_name}"
        end
        if column.identity?
          raise ArgumentError, "Cannot update identity column #{name.inspect} on table #{table_name}"
        end
        if column.primary_key?
          raise ArgumentError, "Cannot update primary key column #{name.inspect} on table #{table_name}"
        end
        if @conflict_target.columns.include?(name)
          raise ArgumentError, "Cannot update conflict target column #{name.inspect} on table #{table_name}"
        end
        if name == :created_at
          raise ArgumentError, "Cannot update protected timestamp column :created_at on table #{table_name}"
        end
        if name == version_column_name && increment_lock_version?
          raise ArgumentError, "Cannot update protected version column #{version_column_name.inspect} on table #{table_name}"
        end
      end

      def version_column_name
        @target.locking_column || :lock_version
      end

      def increment_lock_version?
        return @increment_lock_version if defined?(@increment_lock_version)

        version_col = version_column_name
        column = @target.table.column(version_col)
        @increment_lock_version = !column.nil? &&
          !column.generated? &&
          !column.identity? &&
          !column.primary_key? &&
          !@conflict_target.columns.include?(version_col) &&
          INTEGER_TYPE_NAMES.include?(column.type_name)
      end

      def serialize_rows!(values, codecs)
        values.map! do |row|
          codecs.map { |name, codec| codec.serialize(row.fetch(name), field: name) }
        end
      end

      def validate_unique_conflict_keys!(values)
        key_indices = @conflict_target.columns.map { |col| @columns.index(col) }
        return if key_indices.any?(&:nil?)

        seen = {}
        values.each do |row|
          key = key_indices.map { |idx| row[idx] }
          next if key.any?(&:nil?)
          if seen.key?(key)
            raise ArgumentError,
              "Duplicate conflict key for #{@conflict_target.columns.inspect} in upsert_all rows"
          end

          seen[key] = true
        end
      end

      def returning_columns(returning)
        case returning
        when nil then Array(@target.table.primary_key)
        when false then []
        when true, :* then :*
        else
          keys = returning.is_a?(Array) ? returning : [returning]
          names = keys.map { |key| InsertAttributes.normalize_key!(key) }
          raise ArgumentError, "Duplicate returning column" unless names.uniq.size == names.size

          names.each { |name| @target.column!(name) }
        end
      end

      def upsert_batches(values, size)
        statements = {}
        rows = []
        count = values.each_slice(size).sum do |batch|
          sql = statements[batch.size] ||= upsert_sql(batch.size)
          result = @target.execute_write_sql(sql, batch.flatten(1), category: :insert)
          rows.concat(returned_rows(result)) unless result.empty?
          result.affected_rows
        end
        BulkInsertResult.new(count, rows.freeze)
      rescue InvalidStatementError => error
        IndexCatalog.invalidate(@target.adapter, @target.table) if error.sqlstate == "42P10"
        raise
      end

      def returned_rows(result)
        mode = (@returning == :*) ? :record : :projection
        @mapper ||= @target.mapper(mode)
        rows = @mapper.map(result)
        (mode == :record) ? rows : rows.map(&:to_h)
      end

      def upsert_sql(size)
        sql = "INSERT INTO #{@quoter.quote_table_name(@target.table_name)}"
        sql << " (#{quoted_columns(@columns)}) VALUES "
        index = 0
        sql << Array.new(size) do
          "(" + @columns.map { "$#{index += 1}" }.join(", ") + ")"
        end.join(", ")
        sql << " ON CONFLICT #{conflict_clause} DO UPDATE SET #{update_assignments}"
        if @returning == :*
          sql << " RETURNING *"
        elsif !@returning.empty?
          sql << " RETURNING #{quoted_columns(@returning)}"
        end
        sql
      end

      def conflict_clause
        if @conflict_target.constraint_name
          "ON CONSTRAINT #{quote_identifier(@conflict_target.constraint_name)}"
        else
          "(#{quoted_columns(@conflict_target.columns)})"
        end
      end

      def update_assignments
        assignments = @update_columns.map do |name|
          quoted = quote_identifier(name)
          "#{quoted} = EXCLUDED.#{quoted}"
        end
        if increment_lock_version?
          table_ref = quote_identifier(@target.table.name)
          quoted_ver = quote_identifier(version_column_name)
          assignments << "#{quoted_ver} = #{table_ref}.#{quoted_ver} + 1"
        end
        assignments.join(", ")
      end

      def quoted_columns(names)
        names.map { |name| quote_identifier(name) }.join(", ")
      end

      def quote_identifier(name)
        (name == :* || name == "*") ? '"*"' : @quoter.quote_column_name(name)
      end
    end
    private_constant :Upserter
  end
end
