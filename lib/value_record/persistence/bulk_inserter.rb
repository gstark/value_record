# frozen_string_literal: true

module ValueRecord
  BulkInsertResult = Data.define(:inserted_count, :rows) do
    alias_method :count, :inserted_count

    def empty?
      inserted_count.zero?
    end
  end

  module Persistence
    class BulkInserter
      MAX_PARAMETERS = 65_535

      def initialize(model)
        @model = model
      end

      def call(rows, returning:, batch_size:, skip_duplicates:)
        raise ArgumentError, "Expected an Array of rows" unless rows.is_a?(Array)
        if !batch_size.nil? && !(batch_size.is_a?(Integer) && batch_size.positive?)
          raise ArgumentError, "batch_size must be a positive Integer"
        end
        return BulkInsertResult.new(0, [].freeze) if rows.empty?

        values = normalize_rows(rows)
        @target = InsertTarget.new(@model)
        @quoter = Arel::Quoter.default
        @skip_duplicates = skip_duplicates
        @returning = returning_columns(returning)
        serialize_rows!(values)

        limit = @columns.empty? ? 1 : MAX_PARAMETERS / @columns.size
        size = batch_size ? [batch_size, limit].min : limit
        return insert_batches(values, size) if values.size <= size

        unless @target.adapter.respond_to?(:transaction)
          operation = skip_duplicates ? "insert_all" : "insert_all!"
          raise ConfigurationError, "Multi-batch #{operation} requires an adapter supporting #transaction"
        end
        @target.adapter.transaction { insert_batches(values, size) }
      end

      private

      # Serialize the normalized copies before any INSERT, even for later batches.
      def serialize_rows!(values)
        codecs = @columns.to_h { |name| [name, @target.insert_codec!(name)] }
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

      def insert_batches(values, size)
        statements = {}
        rows = []
        count = values.each_slice(size).sum do |batch|
          sql = statements[batch.size] ||= insert_sql(batch.size)
          result = @target.execute_write_sql(sql, batch.flatten(1), category: :insert)
          rows.concat(returned_rows(result)) unless result.empty?
          result.affected_rows
        end
        BulkInsertResult.new(count, rows.freeze)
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

      def insert_sql(size)
        sql = "INSERT INTO #{@quoter.quote_table_name(@target.table_name)}"
        if @columns.empty?
          sql << " DEFAULT VALUES"
        else
          sql << " (#{quoted_columns(@columns)}) VALUES "
          index = 0
          sql << Array.new(size) do
            "(" + @columns.map { "$#{index += 1}" }.join(", ") + ")"
          end.join(", ")
        end
        sql << " ON CONFLICT DO NOTHING" if @skip_duplicates
        if @returning == :*
          sql << " RETURNING *"
        elsif !@returning.empty?
          sql << " RETURNING #{quoted_columns(@returning)}"
        end
        sql
      end

      def quoted_columns(names)
        # The quoter treats * as a wildcard. Here every name is a literal column.
        names.map { |name| (name == :*) ? '"*"' : @quoter.quote_column_name(name) }.join(", ")
      end
    end
    private_constant :BulkInserter
  end
end
