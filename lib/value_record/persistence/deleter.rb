# frozen_string_literal: true

require "value_record/projection"
require "value_record/record"

module ValueRecord
  module Persistence
    class Deleter
      NON_SCALAR_KEY_TYPES = [Hash, Array, Range].freeze
      private_constant :NON_SCALAR_KEY_TYPES

      def initialize(model)
        @model = model
      end

      def call(target)
        return delete_snapshot(target) if target.instance_of?(@model)

        delete_by_key(target)
      end

      private

      def delete_snapshot(record)
        raise RecordNotPersistedError, "cannot delete an unsaved #{@model}" unless record.persisted?
        ensure_model_primary_key!

        write_target = InsertTarget.new(@model, snapshot: record)
        execute_delete(write_target, write_target.snapshot_conditions)
      end

      def delete_by_key(id)
        validate_key!(id)
        ensure_model_primary_key!

        write_target = InsertTarget.new(@model)
        pk = write_target.primary_key!
        pk_bind = write_target.bind(pk, id, assignment: false)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if pk_bind.value.nil?

        execute_delete(write_target, {pk => pk_bind})
      end

      def ensure_model_primary_key!
        return unless @model.respond_to?(:primary_key) && @model.primary_key.nil?

        raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}"
      end

      def validate_key!(id)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if id.nil?

        if id.is_a?(Record) || id.is_a?(Projection)
          raise TypeError, "expected #{@model}, got #{id.class}"
        end

        return unless NON_SCALAR_KEY_TYPES.any? { |type| id.is_a?(type) }

        raise TypeError, "expected #{@model} or a primary key scalar, got #{id.class}"
      end

      def execute_delete(write_target, where)
        compiled = Arel::WriteCompiler.compile_delete(
          table: write_target.table_name,
          where:,
          returning: :*
        )
        # Return a deeply frozen snapshot marked unpersisted because the row no longer exists in PostgreSQL.
        rows = write_target.with_single_row_guard do
          deleted = write_target.execute_write_and_map(compiled, category: :delete, mode: :record, persisted: false)
          if deleted.size > 1
            raise Error, "Expected DELETE ... RETURNING * to return 1 row, got #{deleted.size}"
          end
          deleted
        end
        write_target.raise_write_miss!(:delete, where) if rows.empty?

        rows.fetch(0)
      end
    end
    private_constant :Deleter
  end
end
