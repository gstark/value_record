# frozen_string_literal: true

module ValueRecord
  BulkInsertResult = Data.define(:inserted_count, :rows) do
    alias_method :count, :inserted_count

    def empty?
      inserted_count.zero?
    end
  end

  module Persistence
    class BulkWriter
      MAX_PARAMETERS = 65_535
      PLACEHOLDERS = Array.new(1024) { |i| "$#{i + 1}".freeze }.freeze
      UNNEST_TYPES = {
        "int2" => ["int2[]", false, "smallint"].freeze,
        "int4" => ["int4[]", false, "integer"].freeze,
        "int8" => ["int8[]", false, "bigint"].freeze,
        "bool" => ["bool[]", false, "boolean"].freeze,
        "float4" => ["float4[]", false, "real"].freeze,
        "float8" => ["float8[]", false, "double precision"].freeze,
        "numeric" => ["numeric[]", false, "numeric"].freeze,
        "uuid" => ["uuid[]", false, "uuid"].freeze,
        "text" => ["text[]", true, "text"].freeze,
        "varchar" => ["varchar[]", true, "character varying"].freeze,
        "date" => ["date[]", true, "date"].freeze,
        "timestamp" => ["timestamp[]", true, "timestamp without time zone"].freeze,
        "timestamptz" => ["timestamptz[]", true, "timestamp with time zone"].freeze,
        "json" => ["json[]", true, "json"].freeze,
        "jsonb" => ["jsonb[]", true, "jsonb"].freeze
      }.freeze
      private_constant :MAX_PARAMETERS, :PLACEHOLDERS, :UNNEST_TYPES

      def initialize(model)
        @model = model
      end

      private

      def validate_batch!(rows, batch_size)
        raise ArgumentError, "Expected an Array of rows" unless rows.is_a?(Array)
        if !batch_size.nil? && !(batch_size.is_a?(Integer) && batch_size.positive?)
          raise ArgumentError, "batch_size must be a positive Integer"
        end
      end

      def prepare_rows(rows)
        values = normalize_rows(rows)
        @target = InsertTarget.new(@model)
        @quoter = Arel::Quoter.default
        values
      end

      def batch_size_for(batch_size)
        limit = @columns.empty? ? 1 : MAX_PARAMETERS / @columns.size
        batch_size ? [batch_size, limit].min : limit
      end

      def run_batches(values, size, operation)
        return insert_batches(values, size) if values.size <= size

        unless @target.adapter.respond_to?(:transaction)
          raise ConfigurationError, "Multi-batch #{operation} requires an adapter supporting #transaction"
        end
        @target.adapter.transaction { insert_batches(values, size) }
      end

      def insert_codecs
        @columns.to_h { |name| [name, @target.insert_codec!(name)] }
      end

      # Serialize the normalized copies before any INSERT, even for later batches.
      def serialize_rows!(values, codecs)
        values.map! do |row|
          codecs.map { |name, codec| Types.serialize_once(codec, row.fetch(name), field: name) }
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

      def normalize_rows(rows)
        first = InsertAttributes.normalize(rows[0])
        @columns = first.keys
        col_count = @columns.length
        len = rows.length
        result = Array.new(len)
        result[0] = first
        i = 1
        while i < len
          row = rows[i]
          if row.is_a?(Hash) && row.size == col_count && same_symbol_keys?(row, @columns, col_count)
            result[i] = row
          else
            attributes = InsertAttributes.normalize(row)
            unless attributes.size == col_count && @columns.all? { |name| attributes.key?(name) }
              missing = @columns - attributes.keys
              extra = attributes.keys - @columns
              raise ArgumentError, "Inconsistent columns in row #{i + 1} (missing: #{missing.inspect}, extra: #{extra.inspect})"
            end
            result[i] = attributes
          end
          i += 1
        end
        result
      end

      def same_symbol_keys?(row, columns, col_count)
        j = 0
        while j < col_count
          return false unless row.key?(columns[j])

          j += 1
        end
        true
      end

      def insert_batches(values, size)
        statements = {}
        rows = []
        @batch_index = 0
        use_raw = @target.adapter.respond_to?(:execute_raw)
        count = values.each_slice(size).sum do |batch|
          sql = statements[batch.size] ||= insert_sql(batch.size)
          binds = flatten_batch_binds(batch)
          if use_raw
            affected, returned = execute_raw_bulk_write(sql, binds, preparable: false)
            rows.concat(returned) unless returned.empty?
            @batch_index += 1
            affected
          else
            result = @target.execute_write_sql(sql, binds, category: :insert)
            rows.concat(returned_rows(result)) unless result.empty?
            @batch_index += 1
            result.affected_rows
          end
        end
        BulkInsertResult.new(count, rows.freeze)
      end

      def flatten_batch_binds(batch)
        row_count = batch.length
        return [] if row_count.zero? || @columns.empty?

        col_count = @columns.length
        binds = Array.new(row_count * col_count)
        pos = 0
        r = 0
        while r < row_count
          row = batch[r]
          c = 0
          while c < col_count
            binds[pos] = row[c]
            pos += 1
            c += 1
          end
          r += 1
        end
        binds
      end

      def execute_raw_bulk_write(sql, binds, preparable:)
        mode = (@returning == :*) ? :record : :projection
        has_returning = (@returning == :*) || !@returning.empty?
        @mapper ||= @target.mapper(mode) if has_returning
        @target.adapter.execute_raw(sql, binds, category: :insert, preparable:) do |pg_result|
          affected = pg_result.cmd_tuples
          if !has_returning || pg_result.ntuples.zero?
            [affected, []]
          elsif mode == :record
            mapped = begin
              @mapper.map_pg_result(pg_result, persisted: true)
            rescue IncompleteRecordError
              @mapper = @target.reload_table_mapper
              @mapper.map_pg_result(pg_result, persisted: true)
            end
            [affected, mapped]
          else
            [affected, @mapper.map_pg_hashes(pg_result)]
          end
        end
      rescue ConstraintViolation => error
        WriteSupport.raise_constraint_violation(error)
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

      def build_insert_sql(size, alias_target: false, guard: nil)
        sql = +"INSERT INTO " << @quoter.quote_table_name(@target.table_name)
        sql << " AS vr_target" if alias_target
        if @columns.empty?
          sql << " DEFAULT VALUES"
        else
          sql << " (" << quoted_columns(@columns) << ") VALUES "
          col_count = @columns.length
          index = 0
          guard_sql = if guard
            column = @target.table.column!(@columns.first)
            "CASE WHEN (#{guard}) THEN $1::#{column.base_sql_type || column.sql_type} END"
          end
          r = 0
          while r < size
            sql << ", " unless r == 0
            sql << "("
            c = 0
            while c < col_count
              sql << ", " unless c == 0
              sql << if r == 0 && c == 0 && guard_sql
                guard_sql
              else
                PLACEHOLDERS[index] || "$#{index + 1}"
              end
              index += 1
              c += 1
            end
            sql << ")"
            r += 1
          end
        end
        yield sql
        if @returning == :*
          sql << " RETURNING *"
        elsif !@returning.empty?
          sql << " RETURNING " << quoted_columns(@returning)
        end
        sql.freeze
      end

      def quoted_columns(names)
        # The quoter treats * as a wildcard. Here every name is a literal column.
        names.map { |name| quote_identifier(name) }.join(", ")
      end

      def quote_identifier(name)
        (name == :* || name == "*") ? '"*"' : @quoter.quote_column_name(name)
      end
    end
    private_constant :BulkWriter

    class BulkInserter < BulkWriter
      def call(rows, returning:, batch_size:, skip_duplicates:)
        validate_batch!(rows, batch_size)
        return BulkInsertResult.new(0, [].freeze) if rows.empty?

        values = prepare_rows(rows)
        @skip_duplicates = skip_duplicates
        @returning = returning_columns(returning)
        codecs = insert_codecs
        if unnest_eligible?(codecs)
          run_unnest_batches(values, codecs, batch_size)
        else
          serialize_rows!(values, codecs)
          run_batches(values, batch_size_for(batch_size), skip_duplicates ? "insert_all" : "insert_all!")
        end
      end

      private

      def unnest_eligible?(codecs)
        return false if @columns.empty?

        @columns.all? do |name|
          col = @target.table.column(name)
          next false unless col

          entry = UNNEST_TYPES[col.type_name]
          entry && (col.base_sql_type.nil? || col.base_sql_type == entry[2]) && Types.trusted_builtin_codec?(codecs[name])
        end
      end

      def run_unnest_batches(values, codecs, batch_size)
        col_count = @columns.length
        specs = Array.new(col_count) do |c|
          name = @columns[c]
          col = @target.table.column(name)
          cast_type, quote_elem = UNNEST_TYPES.fetch(col.type_name)
          [name, codecs[name], cast_type, quote_elem]
        end

        # Validate & serialize all rows before executing any batch.
        row_count = values.length
        serialized = Array.new(row_count) do |r|
          row = values[r]
          Array.new(col_count) do |c|
            name, codec = specs[c]
            Types.serialize_once(codec, row.fetch(name), field: name)
          end
        end

        size = batch_size || row_count
        sql = build_unnest_sql(specs)
        if row_count <= size
          execute_unnest_slices(serialized, specs, sql, size)
        else
          unless @target.adapter.respond_to?(:transaction)
            operation = @skip_duplicates ? "insert_all" : "insert_all!"
            raise ConfigurationError, "Multi-batch #{operation} requires an adapter supporting #transaction"
          end
          @target.adapter.transaction { execute_unnest_slices(serialized, specs, sql, size) }
        end
      end

      def execute_unnest_slices(serialized, specs, sql, size)
        rows = []
        col_count = specs.length
        use_raw = @target.adapter.respond_to?(:execute_raw)
        count = 0
        offset = 0
        total = serialized.length
        while offset < total
          slice_len = [size, total - offset].min
          binds = Array.new(col_count) do |c|
            encode_unnest_column(serialized, offset, slice_len, c, specs[c][3])
          end
          if use_raw
            affected, returned = execute_raw_bulk_write(sql, binds, preparable: @returning != :*)
            rows.concat(returned) unless returned.empty?
            count += affected
          else
            result = @target.execute_write_sql(sql, binds, category: :insert)
            rows.concat(returned_rows(result)) unless result.empty?
            count += result.affected_rows
          end
          offset += slice_len
        end
        BulkInsertResult.new(count, rows.freeze)
      end

      def build_unnest_sql(specs)
        sql = +"INSERT INTO " << @quoter.quote_table_name(@target.table_name)
        sql << " (" << quoted_columns(@columns) << ") SELECT * FROM unnest("
        i = 0
        len = specs.length
        while i < len
          sql << ", " unless i == 0
          sql << (PLACEHOLDERS[i] || "$#{i + 1}") << "::" << specs[i][2]
          i += 1
        end
        sql << ")"
        sql << " ON CONFLICT DO NOTHING" if @skip_duplicates
        if @returning == :*
          sql << " RETURNING *"
        elsif !@returning.empty?
          sql << " RETURNING " << quoted_columns(@returning)
        end
        sql.freeze
      end

      def encode_unnest_column(serialized, offset, slice_len, col_idx, quote_elem)
        buf = +"{"
        i = 0
        if quote_elem
          while i < slice_len
            buf << "," unless i == 0
            val = serialized[offset + i][col_idx]
            if val.nil?
              buf << "NULL"
            else
              str = val.is_a?(String) ? val : val.to_s
              buf << '"'
              buf << if str.include?("\\") || str.include?('"')
                str.gsub("\\") { "\\\\" }.gsub('"') { '\"' }
              else
                str
              end
              buf << '"'
            end
            i += 1
          end
        else
          while i < slice_len
            buf << "," unless i == 0
            val = serialized[offset + i][col_idx]
            buf << if val.nil?
              "NULL"
            elsif val.equal?(true)
              "t"
            elsif val.equal?(false)
              "f"
            elsif val.is_a?(String)
              val
            else
              val.to_s
            end
            i += 1
          end
        end
        buf << "}"
      end

      def insert_sql(size)
        build_insert_sql(size) { |sql| sql << " ON CONFLICT DO NOTHING" if @skip_duplicates }
      end
    end
    private_constant :BulkInserter
  end
end
