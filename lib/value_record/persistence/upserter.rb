# frozen_string_literal: true

require "value_record/relation/finder_methods"

module ValueRecord
  module Persistence
    class Upserter
      MAX_PARAMETERS = BulkInserter::MAX_PARAMETERS
      INTEGER_TYPE_NAMES = %w[int2 int4 int8].freeze
      STALE_INDEX_SENTINEL = "__vr_stale_index"
      POSTGRES_EPOCH = Time.utc(2000).to_i
      NAN_KEY_SENTINEL = Object.new.freeze

      IndexInfo = Data.define(
        :index_name, :index_oid, :constraint_name, :unique, :primary, :valid,
        :partial, :expression, :deferrable, :nulls_not_distinct, :default_collation_and_opclass, :columns
      )

      ConflictTarget = Data.define(:columns, :constraint_name, :index_name, :index_oid, :nulls_not_distinct)

      module IndexCatalog
        CATALOG_SQL = <<~SQL
          SELECT
            i.relname AS index_name,
            idx.indexrelid::bigint AS index_oid,
            idx.indisunique AS is_unique,
            idx.indisprimary AS is_primary,
            idx.indisvalid AS is_valid,
            idx.indisready AS is_ready,
            idx.indpred IS NOT NULL AS is_partial,
            idx.indexprs IS NOT NULL AS has_expressions,
            idx.indnullsnotdistinct AS nulls_not_distinct,
            con.conname AS constraint_name,
            con.condeferrable AS is_deferrable,
            k.attnum AS key_attnum,
            a.attname AS column_name,
            (idx.indcollation[k.ordinality - 1] = 0 OR idx.indcollation[k.ordinality - 1] = a.attcollation)
              AND opc.opcdefault AS default_collation_and_opclass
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
          LEFT JOIN pg_catalog.pg_opclass opc ON opc.oid = idx.indclass[k.ordinality - 1]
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
          cache = cache_for(adapter)
          cached = @mutex.synchronize { cache[table.cache_token] }
          return [cached, true] if cached

          [reload(adapter, table, cache), false]
        end

        def self.reload(adapter, table, cache = cache_for(adapter))
          indexes = introspect(adapter, table)
          @mutex.synchronize { cache[table.cache_token] = indexes }
          indexes
        end

        def self.invalidate(adapter, table)
          cache = cache_for(adapter)
          @mutex.synchronize { cache.delete(table.cache_token) }
          nil
        end

        def self.cache_for(adapter)
          unless adapter.respond_to?(:in_transaction?) && adapter.in_transaction?
            return @mutex.synchronize { @caches[adapter] ||= ObjectSpace::WeakKeyMap.new }
          end

          # Keep uncommitted DDL on the current frame. A savepoint can change
          # the parent's indexes on release, so expire earlier generations.
          return ObjectSpace::WeakKeyMap.new unless adapter.respond_to?(:transaction_stack, true)

          stack = adapter.send(:transaction_stack)
          frame = stack.last
          generation = stack.first.savepoint_count
          previous, cache = frame.instance_variable_get(:@upsert_indexes)
          return cache if previous == generation

          cache = ObjectSpace::WeakKeyMap.new
          frame.instance_variable_set(:@upsert_indexes, [generation, cache])
          cache
        end
        private_class_method :cache_for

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
              index_oid: first["index_oid"].to_i,
              constraint_name: first["constraint_name"] ? -first["constraint_name"] : nil,
              unique: first["is_unique"] == true,
              primary: first["is_primary"] == true,
              valid: first["is_valid"] == true && first["is_ready"] == true,
              partial: first["is_partial"] == true,
              expression:,
              deferrable: first["is_deferrable"] == true,
              nulls_not_distinct: first["nulls_not_distinct"] == true,
              default_collation_and_opclass: group.all? { |row| row["default_collation_and_opclass"] == true },
              columns:
            )
          end.freeze
        end
        private_class_method :introspect
      end

      private_constant :MAX_PARAMETERS, :POSTGRES_EPOCH, :INTEGER_TYPE_NAMES, :STALE_INDEX_SENTINEL, :NAN_KEY_SENTINEL,
        :IndexInfo, :ConflictTarget, :IndexCatalog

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
        codecs = @columns.to_h { |name| [name, @target.insert_codec!(name)] }
        prepare_upsert_plan!(unique_spec, explicit_updates)
        @returning = returning_columns(returning)
        serialize_rows!(values, codecs)
        validate_unique_conflict_keys!(values)

        limit = MAX_PARAMETERS / @columns.size
        size = batch_size ? [batch_size, limit].min : limit
        run_upsert_with_stale_index_retry(values, size, unique_spec, explicit_updates)
      end

      private

      def prepare_upsert_plan!(unique_spec, explicit_updates)
        remove_instance_variable(:@increment_lock_version) if defined?(@increment_lock_version)
        @conflict_target = resolve_conflict_target(unique_spec)
        if @target.locking_column && @conflict_target.columns.include?(@target.locking_column)
          raise ArgumentError,
            "Cannot use optimistic locking column #{@target.locking_column.inspect} in upsert_all conflict target " \
            "for table #{@target.table.qualified_name.inspect}"
        end
        @update_columns = resolve_update_columns(explicit_updates)
      end

      def run_upsert_with_stale_index_retry(values, size, unique_spec, explicit_updates)
        retried = false
        begin
          return upsert_batches(values, size) if values.size <= size

          unless @target.adapter.respond_to?(:transaction)
            raise ConfigurationError, "Multi-batch upsert_all requires an adapter supporting #transaction"
          end
          @target.adapter.transaction { upsert_batches(values, size) }
        rescue StatementError => error
          stale = error.sqlstate == "22P02" && stale_index_error?(error)
          # Invalidate the cache that supplied the plan, after any batch transaction unwinds.
          IndexCatalog.invalidate(@target.adapter, @target.table) if stale || error.sqlstate == "42P10" || error.sqlstate == "42704"
          raise unless stale && @batch_index == 0

          if retried || @target.adapter.in_transaction?
            raise InvalidStatementError, "Unique index #{@conflict_target.index_name.inspect} changed during upsert_all"
          end

          retried = true
          prepare_upsert_plan!(unique_spec, explicit_updates)
          validate_unique_conflict_keys!(values)
          retry
        end
      end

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
        @cached_indexes = from_cache
        resolve_conflict_target_from(unique_spec, indexes)
      rescue ArgumentError
        raise unless from_cache

        fresh = IndexCatalog.reload(@target.adapter, @target.table)
        raise if fresh == indexes

        @cached_indexes = false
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
          unless constraint_name
            siblings = inferred_indexes(matching_column_indexes(matched.columns, indexes))
            if siblings.any? { |idx| idx.nulls_not_distinct != matched.nulls_not_distinct }
              raise ArgumentError, "Ambiguous unique_by #{unique_by.inspect}: indexes disagree on NULLS NOT DISTINCT"
            end
          end
          return ConflictTarget.new(
            columns: matched.columns,
            constraint_name:,
            index_name: matched.index_name,
            index_oid: matched.index_oid,
            nulls_not_distinct: matched.nulls_not_distinct
          )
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

      def inferred_indexes(matches)
        # Bare column inference can also select siblings with custom comparison rules.
        matches.select { |idx| idx.unique && !idx.partial && !idx.deferrable && idx.valid }.each do |idx|
          unless idx.default_collation_and_opclass
            raise ArgumentError, "Unique index #{idx.index_name.inspect} uses a non-default collation or operator class"
          end
        end
      end

      def resolve_matched_column_indexes(matches, raw_target)
        usable = inferred_indexes(matches)
        unless usable.empty?
          return ConflictTarget.new(
            columns: usable.first.columns,
            constraint_name: nil,
            index_name: nil,
            index_oid: nil,
            nulls_not_distinct: usable.any?(&:nulls_not_distinct)
          )
        end

        if (rejected = matches.find(&:unique))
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
          codecs.map { |name, codec| Types.serialize_once(codec, row.fetch(name), field: name) }
        end
      end

      def validate_unique_conflict_keys!(values)
        omitted = @conflict_target.columns - @columns
        unless omitted.empty?
          return unless @conflict_target.nulls_not_distinct
          return unless omitted.all? { |col| implicit_null?(col) }
        end

        # Implicit NULLs are identical across rows. Compare the supplied columns.
        folding = nil
        key_specs = (@conflict_target.columns - omitted).map do |col|
          column = @target.table.column(col)
          index = @columns.index(col)
          type = column&.type_name
          if type == "citext"
            type = folding ||= CitextKeys.new(@target.adapter)
            values.each { |row| folding.add(row[index]) }
          end
          [index, type, column&.type_modifier]
        end

        folding&.load_pending

        seen = {}
        values.each do |row|
          key = key_specs.map { |idx, type_name, type_modifier| normalize_conflict_key_value(row[idx], type_name, type_modifier) }
          next if key.any?(&:nil?) && !@conflict_target.nulls_not_distinct
          if seen.key?(key)
            raise ArgumentError,
              "Duplicate conflict key for #{@conflict_target.columns.inspect} in upsert_all rows"
          end

          seen[key] = true
        end
      end

      def implicit_null?(name)
        column = @target.table.column(name)
        column&.nullable? && !column.has_default?
      end

      def normalize_conflict_key_value(value, type_name, type_modifier = nil)
        return nil if value.nil?

        case type_name
        when CitextKeys
          type_name.fold(value)
        when "varchar"
          return value unless type_modifier && type_modifier > 4

          limit = type_modifier - 4
          (value.length > limit && /\A +\z/.match?(value[limit..])) ? value[0, limit] : value
        when "name"
          (value.bytesize > 63) ? value.byteslice(0, 63).scrub("") : value
        when "bpchar"
          value.is_a?(String) ? value.sub(/ +\z/, "") : value
        when "timestamp", "timestamptz"
          return value unless (0..5).cover?(type_modifier)
          return value if value == "infinity" || value == "-infinity"

          # PostgreSQL rounds ties away from its epoch, including dates before 2000.
          begin
            (Time.iso8601(value).to_r - POSTGRES_EPOCH).round(type_modifier)
          rescue ArgumentError
            value
          end
        when "jsonb"
          # Keep JSON arrays distinct from PostgreSQL array dimensions.
          [:jsonb, normalize_jsonb_key(JSON.parse(value, decimal_class: BigDecimal))]
        when "numeric", "decimal"
          normalize_numeric_conflict_key(value, type_modifier)
        when "_float4", "_float8", "_jsonb"
          # Decode as text so each serialized leaf uses the scalar comparison rules.
          array = Types::DEFAULT_REGISTRY.resolve!(:_text).deserialize(value)
          [Types::ArrayCodec.pg_lower_bounds(array), normalize_array_key(array, type_name.delete_prefix("_"))]
        when "float4", "float8"
          normalize_float_conflict_key(value, type_name)
        else
          value
        end
      end

      def normalize_array_key(array, element_type)
        array.map do |item|
          if item.is_a?(Array)
            normalize_array_key(item, element_type)
          else
            normalize_conflict_key_value(item, element_type)
          end
        end
      end

      def normalize_jsonb_key(value)
        case value
        when Hash
          # Ruby hashes already compare keys independently of insertion order.
          value.transform_values { |item| normalize_jsonb_key(item) }
        when Array
          value.map { |item| normalize_jsonb_key(item) }
        when Integer, BigDecimal
          value.zero? ? BigDecimal(0) : BigDecimal(value)
        else
          value
        end
      end

      def normalize_numeric_conflict_key(value, type_modifier = nil)
        str = value.to_s.strip
        return NAN_KEY_SENTINEL if str.casecmp?("nan")
        return Float::INFINITY if str.casecmp?("infinity") || str.casecmp?("+infinity")
        return -Float::INFINITY if str.casecmp?("-infinity")

        bd = BigDecimal(str)
        if type_modifier.is_a?(Integer) && type_modifier > 4
          scale = (((type_modifier - 4) & 0x7ff) ^ 1024) - 1024
          bd = bd.round(scale, BigDecimal::ROUND_HALF_UP)
        end
        bd.zero? ? BigDecimal(0) : bd
      rescue ArgumentError
        value
      end

      def normalize_float_conflict_key(value, type_name)
        str = value.to_s.strip
        return NAN_KEY_SENTINEL if str.casecmp?("nan")
        return Float::INFINITY if str.casecmp?("infinity") || str.casecmp?("+infinity")
        return -Float::INFINITY if str.casecmp?("-infinity")

        num = Float(str)
        num = [num].pack("g").unpack1("g") if type_name == "float4"
        (num == 0.0) ? 0.0 : num
      rescue ArgumentError
        value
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
        @batch_index = 0
        count = values.each_slice(size).sum do |batch|
          sql = statements[batch.size] ||= upsert_sql(batch.size)
          result = @target.execute_write_sql(sql, batch.flatten(1), category: :insert)
          rows.concat(returned_rows(result)) unless result.empty?
          @batch_index += 1
          result.affected_rows
        end
        BulkInsertResult.new(count, rows.freeze)
      end

      def stale_index_error?(error)
        error.message.include?(STALE_INDEX_SENTINEL) ||
          error.cause&.message&.include?(STALE_INDEX_SENTINEL) == true
      end

      def returned_rows(result)
        mode = (@returning == :*) ? :record : :projection
        @mapper ||= @target.mapper(mode)
        rows = begin
          @mapper.map(result)
        rescue IncompleteRecordError
          raise unless mode == :record

          @mapper = @target.reload_table_mapper
          @mapper.map(result)
        end
        (mode == :record) ? rows : rows.map(&:to_h)
      end

      def upsert_sql(size)
        sql = "INSERT INTO #{@quoter.quote_table_name(@target.table_name)}"
        # Hide the table name so EXCLUDED always refers to the proposed row.
        sql << " AS vr_target" if @target.table.name == "excluded"
        sql << " (#{quoted_columns(@columns)}) VALUES "
        guard_expr = index_guard_expr
        if guard_expr
          first_col = @target.table.column!(@columns.first)
          first_sql_type = first_col.base_sql_type || first_col.sql_type
        end
        index = 0
        sql << Array.new(size) do
          "(" + @columns.map do
            placeholder = "$#{index += 1}"
            if index == 1 && guard_expr
              "CASE WHEN (#{guard_expr}) THEN #{placeholder}::#{first_sql_type} END"
            else
              placeholder
            end
          end.join(", ") + ")"
        end.join(", ")
        sql << " ON CONFLICT #{conflict_clause} DO UPDATE SET #{update_assignments}"
        if @returning == :*
          sql << " RETURNING *"
        elsif !@returning.empty?
          sql << " RETURNING #{quoted_columns(@returning)}"
        end
        sql
      end

      def index_guard_expr
        return nil unless @conflict_target.index_oid
        return nil if @conflict_target.constraint_name && !@cached_indexes

        qualified = "#{quote_identifier(@target.table.schema)}.#{quote_identifier(@conflict_target.index_name)}"
        "CASE WHEN pg_catalog.to_regclass(#{@quoter.quote(qualified)})::oid = #{@conflict_target.index_oid}::oid " \
          "THEN TRUE ELSE ('#{STALE_INDEX_SENTINEL}_' || pg_catalog.clock_timestamp()::text)::boolean END"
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
          table_ref = if @target.table.name == "excluded"
            "vr_target"
          elsif @target.locking_column
            "#{quote_identifier(@target.table.schema)}.#{quote_identifier(@target.table.name)}"
          else
            quote_identifier(@target.table.name)
          end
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
