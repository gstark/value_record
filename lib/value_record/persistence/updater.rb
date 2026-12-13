# frozen_string_literal: true

require "value_record/projection"
require "value_record/record"

module ValueRecord
  module Persistence
    class Updater
      NON_SCALAR_KEY_TYPES = [Record, Projection, Hash, Array, Range].freeze
      STAR = Arel.star.freeze
      private_constant :NON_SCALAR_KEY_TYPES, :STAR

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
        persisted = record.instance_variable_get(:@persisted)
        raise RecordNotPersistedError, "cannot update an unsaved #{@model}" unless persisted

        record_changes = record.instance_variable_get(:@changes)
        return @model.send(:rebaseline_unchanged, record) if record_changes.empty?

        reject_version_edit!(record_changes)
        raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}" unless @model.primary_key

        target = InsertTarget.new(@model, snapshot: record)
        reject_primary_key_edit!(record_changes, target.primary_key!)
        where = target.snapshot_conditions
        assignments = record_changes.to_h do |name, (_, value)|
          [name, target.bind(name, value)]
        end
        if (column = target.locking_column)
          version = Integer(where.fetch(column).value_for_database.to_s, 10)
          assignments[column] = target.bind(column, version + 1)
        end
        compiled = Arel::WriteCompiler.compile_update(
          table: target.table_name,
          assignments:,
          where:,
          returning: :*
        )
        rows = target.with_single_row_guard do
          written = target.execute_write_and_map(compiled, category: :update, mode: :record)
          if written.size > 1
            raise Error, "Expected UPDATE ... RETURNING * to return 1 row, got #{written.size}"
          end
          written
        end
        target.raise_write_miss!(:update, where) if rows.empty?

        row = rows.fetch(0)
        row.instance_of?(@model) ? row : @model.send(:from_write_row, record, row.to_h)
      end

      def update_by_key(id, attributes, kwargs)
        validate_key!(id)
        normalized = normalize_patch_attributes(attributes, kwargs)
        reject_version_edit!(normalized)
        if @model.respond_to?(:primary_key) && @model.primary_key.nil?
          raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}"
        end

        target = InsertTarget.new(@model)
        pk = target.primary_key!
        reject_primary_key_edit!(normalized, pk)

        pk_bind = target.bind(pk, id, assignment: false)
        raise ArgumentError, "Primary key cannot be nil for #{@model}" if pk_bind.value.nil?

        assignments = normalized.to_h do |name, value|
          [name, target.bind(name, value)]
        end
        compiled = compile_patch(target, assignments, pk, pk_bind)
        rows = target.with_single_row_guard do
          written = target.execute_write_and_map(compiled, category: :update, mode: :record)
          if written.size > 1
            raise Error, "Expected UPDATE ... RETURNING * to return 1 row, got #{written.size}"
          end
          written
        end
        raise target.record_not_found(pk) if rows.empty?

        rows.fetch(0)
      end

      def compile_patch(target, assignments, pk, pk_bind)
        column = target.locking_column
        unless column
          return Arel::WriteCompiler.compile_update(
            table: target.table_name, assignments:, where: {pk => pk_bind}, returning: :*
          )
        end

        # WriteCompiler binds every assignment value. Add the database increment
        # as a complete assignment so only quoted identifiers enter the SQL.
        table = Arel::Table.new(target.table_name)
        manager = Arel::UpdateManager.new(table)
        manager.set(assignments.map { |name, bind| [table[name], bind] })
        quoter = Arel::Quoter.default
        version = quoter.quote_column_name(column)
        source = quoter.quote_table_name(target.table_name)
        manager.ast.values << Arel.sql("#{version} = #{source}.#{version} + 1")
        manager.where(table[pk].eq(Arel::Nodes::BindParam.new(pk_bind)))
        Arel::Compiler.compile(manager.returning(STAR))
      end

      def reject_primary_key_edit!(attributes, pk)
        if attributes.key?(pk)
          raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on #{@model}"
        end
      end

      def reject_version_edit!(attributes)
        column = @model.locking_column
        if column && attributes.key?(column)
          raise ArgumentError, "Cannot change locking column #{column.inspect} on #{@model}"
        end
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
    end
    private_constant :Updater
  end
end
