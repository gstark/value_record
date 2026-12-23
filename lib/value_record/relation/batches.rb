# frozen_string_literal: true

require "date"
require "value_record/schema/errors"

module ValueRecord
  class Relation
    # The primary key must be unique in the result, including after joins.
    # Each batch uses a separate statement snapshot outside a transaction.
    # Inserts and deletes behind the cursor do not change earlier batches.
    # Later queries see committed inserts, updates and deletes ahead of it.
    # Keep the key stable. Moving a row across the cursor can skip or repeat it.
    # For a single snapshot, iterate inside adapter.transaction(isolation: :repeatable_read)
    # (PostgreSQL REPEATABLE READ).
    module Batches
      KEY_TYPES = %w[int2 int4 int8 smallint integer bigint numeric decimal float4 float8
        text varchar bpchar citext name uuid date timestamp timestamptz].freeze
      private_constant :KEY_TYPES

      def find_each(start: nil, finish: nil, batch_size: 1000, order: :asc, &block)
        unless block
          validate_batch_options!(start, finish, batch_size, order, load_schema: false)
          return to_enum(__method__, start:, finish:, batch_size:, order:)
        end

        find_in_batches(start:, finish:, batch_size:, order:) { |batch| batch.each(&block) }
      end

      def find_in_batches(start: nil, finish: nil, batch_size: 1000, order: :asc, &block)
        empty = null_relation? || limit_value == 0
        pk, first, last = validate_batch_options!(start, finish, batch_size, order, load_schema: block && !empty)
        return to_enum(__method__, start:, finish:, batch_size:, order:) unless block
        return if empty

        key = @table[pk]
        ascending = order == :asc
        scope = order(pk => order)
        scope = scope.where(ascending ? key.lteq(last) : key.gteq(last)) if last
        page = scope
        page = scope.where(ascending ? key.gteq(first) : key.lteq(first)) if first

        remaining = limit_value
        # Kernel#loop would swallow StopIteration from the caller and allow a partial commit.
        while true # standard:disable Style/InfiniteLoop
          size = remaining ? [batch_size, remaining].min : batch_size
          batch = page.limit(size).to_a
          break if batch.empty?

          yield batch
          remaining -= batch.size if remaining
          break if batch.size < size || remaining == 0

          last_row = batch.last
          value = last_row.is_a?(Record) ? last_row.send(:attribute_fetch, pk) : last_row.to_h.fetch(pk)
          break if last && value == last.value_before_type_cast

          cursor = finder_bind(pk, value)
          page = scope.where(ascending ? key.gt(cursor) : key.lt(cursor))
        end
      end

      private

      def validate_batch_options!(start, finish, batch_size, order, load_schema:)
        unless batch_size.is_a?(Integer) && batch_size.positive?
          raise ArgumentError, "batch_size must be a positive Integer"
        end
        raise ArgumentError, "order must be :asc or :desc" unless %i[asc desc].include?(order)
        # The cursor must control the full order. Never discard an explicit order or offset.
        raise ArgumentError, "batching cannot use an existing order" unless order_values.empty?
        raise ArgumentError, "batching cannot use an offset" if offset_value
        raise ArgumentError, "batching cannot use group" unless group_values.empty?
        raise ArgumentError, "batching cannot use having" unless having_clause.empty?
        if !joins_values.empty? && has_many_join?
          unless distinct_value
            raise ArgumentError, "batching cannot use a has_many join without distinct"
          end
          if projects_non_owner_columns?
            raise ArgumentError, "batching cannot use a has_many join with projections outside #{@table.name}"
          end
        end
        {start:, finish:}.each do |name, value|
          next if value.nil? || value.is_a?(String) || value.is_a?(Numeric) || value.is_a?(Date) || value.is_a?(Time)

          raise ArgumentError, "#{name} must be a scalar primary key value"
        end

        # Querying treats :id as a default. The catalog can name another key.
        if @model.respond_to?(:primary_key)
          declared = @model.primary_key
          validate_batch_key!(declared) unless declared == :id
        end

        # Only iteration can trigger a catalog query. Use cached metadata immediately.
        return unless load_schema || batch_schema_cached?

        metadata = resolve_table_metadata
        pk = validate_batch_key!(metadata ? metadata.primary_key : declared)
        if metadata
          pk_column = metadata.column!(pk)
          type = pk_column.type_name
          raise ArgumentError, "unsupported batch primary key type #{type}" unless KEY_TYPES.include?(type.to_s)
          if !metadata.view? && pk_column.unique == false
            raise ArgumentError,
              "batching requires primary key #{pk.inspect} to have a unique constraint or unique index on #{metadata.qualified_name}"
          end
          if !metadata.view? && pk_column.nullable?
            raise ArgumentError,
              "batching requires primary key #{pk.inspect} to be NOT NULL on #{metadata.qualified_name}"
          end
        end
        first = finder_bind(pk, start) unless start.nil?
        last = finder_bind(pk, finish) unless finish.nil?
        [pk, first, last]
      rescue Schema::CompositePrimaryKeyError => error
        raise ArgumentError, error.message
      end

      def batch_schema_cached?
        @executor.is_a?(Executor) && @executor.schema_cache.respond_to?(:cached?) &&
          @executor.schema_cache.cached?(@table.name, primary_key: @executor.primary_key)
      end

      def has_many_join?
        return false unless @model.respond_to?(:reflect_on_association)

        joins_values.any? do |join|
          current = @model
          join.path.any? do |step|
            reflection = current.respond_to?(:reflect_on_association) ? current.reflect_on_association(step) : nil
            break false unless reflection
            break true if reflection.macro == :has_many

            current = reflection.target_class
            false
          end
        end
      end

      def projects_non_owner_columns?
        return false if select_values.empty?

        !select_values.all? do |node|
          node.is_a?(Arel::Attributes::Attribute) && node.relation == @table
        end
      end

      def validate_batch_key!(pk)
        raise_missing_primary_key! unless pk
        unless pk.is_a?(String) || pk.is_a?(Symbol)
          raise ArgumentError, "batching requires a single primary key"
        end
        unless select_values.empty? || select_values.include?(@table[pk]) || select_values.include?(@table[Arel.star])
          raise ArgumentError, "select must include the primary key #{pk.inspect} for batching"
        end
        pk.to_sym
      end
    end
  end
end
