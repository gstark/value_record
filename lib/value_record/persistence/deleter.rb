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

        write_target = InsertTarget.new(@model)
        pk = write_target.primary_key!
        id = record.instance_variable_get(:@baseline)&.fetch(pk, nil)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if id.nil?

        pk_bind = write_target.bind(pk, id, assignment: false)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if pk_bind.value.nil?

        execute_delete(write_target, pk, pk_bind)
      end

      def delete_by_key(id)
        validate_key!(id)
        ensure_model_primary_key!

        write_target = InsertTarget.new(@model)
        pk = write_target.primary_key!
        pk_bind = write_target.bind(pk, id, assignment: false)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if pk_bind.value.nil?

        execute_delete(write_target, pk, pk_bind)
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

      def execute_delete(write_target, pk, pk_bind)
        compiled = Arel::WriteCompiler.compile_delete(
          table: write_target.table_name,
          where: {pk => pk_bind},
          returning: [Arel.sql("*")]
        )
        result = write_target.execute_write(compiled, category: :delete)
        raise write_target.record_not_found(pk) if result.rows.empty?

        rows = write_target.mapper(:record).map(result)
        unless rows.size == 1
          raise Error, "Expected DELETE ... RETURNING * to return 1 row, got #{rows.size}"
        end

        # Return a deeply frozen snapshot marked unpersisted because the row no longer exists in PostgreSQL.
        @model.send(:instantiate_snapshot, rows.fetch(0).to_h, baseline: nil, persisted: false)
      end
    end
    private_constant :Deleter
  end
end
