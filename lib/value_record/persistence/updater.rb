# frozen_string_literal: true

require "value_record/projection"
require "value_record/record"

module ValueRecord
  module Persistence
    class Updater
      NON_SCALAR_KEY_TYPES = [Record, Projection, Hash, Array, Range].freeze
      private_constant :NON_SCALAR_KEY_TYPES

      def initialize(model)
        @model = model
      end

      def call(target, attributes = UNSPECIFIED, kwargs = {})
        if attributes.equal?(UNSPECIFIED) && kwargs.empty?
          return update_snapshot(target) if target.instance_of?(@model)
          if target.nil? || non_scalar_key?(target)
            raise TypeError, "expected #{@model}, got #{target.class}"
          end

          raise ArgumentError, "Patch attributes cannot be empty"
        end

        update_by_key(target, attributes, kwargs)
      end

      private

      def update_snapshot(record)
        raise RecordNotPersistedError, "cannot update an unsaved #{@model}" unless record.persisted?
        return @model.send(:rebaseline_unchanged, record) unless record.changed?
        raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}" unless @model.primary_key

        target = InsertTarget.new(@model)
        pk = target.primary_key!
        compiled = compile_snapshot_update(target, record, pk)
        result = target.execute_write(compiled, category: :update)
        raise target.record_not_found(pk) if result.rows.empty?

        row = target.mapper(:projection).map(result).fetch(0)
        @model.send(:from_write_row, record, row.to_h)
      end

      def update_by_key(id, attributes, kwargs)
        validate_key!(id)
        normalized = normalize_patch_attributes(attributes, kwargs)
        if @model.respond_to?(:primary_key) && @model.primary_key.nil?
          raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}"
        end

        target = InsertTarget.new(@model)
        pk = target.primary_key!
        if normalized.key?(pk)
          raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on #{@model}"
        end

        pk_bind = target.bind(pk, id, assignment: false)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if pk_bind.value.nil?

        assignments = normalized.to_h do |name, value|
          [name, target.bind(name, value)]
        end
        compiled = Arel::WriteCompiler.compile_update(
          table: target.table_name,
          assignments:,
          where: {pk => pk_bind},
          returning: [Arel.sql("*")]
        )
        result = target.execute_write(compiled, category: :update)
        raise target.record_not_found(pk) if result.rows.empty?

        rows = target.mapper(:record).map(result)
        unless rows.size == 1
          raise Error, "Expected UPDATE ... RETURNING * to return 1 row, got #{rows.size}"
        end

        rows.fetch(0)
      end

      def validate_key!(id)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if id.nil?
        return unless non_scalar_key?(id)

        raise TypeError, "Expected a primary key scalar for #{@model}, got #{id.class}"
      end

      def non_scalar_key?(value)
        NON_SCALAR_KEY_TYPES.any? { |type| value.is_a?(type) }
      end

      def normalize_patch_attributes(attributes, kwargs)
        raw = if !attributes.equal?(UNSPECIFIED) && !kwargs.empty?
          raise ArgumentError, "Cannot pass both positional attributes and keyword arguments"
        elsif attributes.equal?(UNSPECIFIED)
          kwargs
        else
          attributes
        end

        normalized = InsertAttributes.normalize(raw)
        raise ArgumentError, "Patch attributes cannot be empty" if normalized.empty?

        normalized
      end

      def compile_snapshot_update(target, record, pk)
        id = record.instance_variable_get(:@baseline)&.fetch(pk, nil)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if id.nil?

        pk_bind = target.bind(pk, id, assignment: false)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if pk_bind.value.nil?

        assignments = record.changes.to_h do |name, (_, value)|
          [name, target.bind(name, value)]
        end
        Arel::WriteCompiler.compile_update(
          table: target.table_name,
          assignments:,
          where: {pk => pk_bind},
          returning: [Arel.sql("*")]
        )
      end
    end
    private_constant :Updater
  end
end
