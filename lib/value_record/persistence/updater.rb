# frozen_string_literal: true

module ValueRecord
  module Persistence
    class Updater
      def initialize(model)
        @model = model
      end

      def call(record)
        raise TypeError, "expected #{@model}, got #{record.class}" unless record.instance_of?(@model)
        raise RecordNotPersistedError, "cannot update an unsaved #{@model}" unless record.persisted?
        return @model.send(:rebaseline_unchanged, record) unless record.changed?
        raise MissingPrimaryKeyError, "Primary key is not defined for #{@model}" unless @model.primary_key

        target = InsertTarget.new(@model)
        pk = target.table.primary_key
        compiled = compile_update(target, record, pk)
        result = execute(target.adapter, compiled)
        if result.rows.empty?
          label = @model.name || @model.inspect
          raise RecordNotFound.new("Couldn't find #{label} with primary key #{pk.inspect}", model: label, primary_key: pk)
        end

        row = target.mapper(:projection).map(result).fetch(0)
        @model.send(:from_write_row, record, row.to_h)
      end

      private

      def compile_update(target, record, pk)
        id = pk && record.instance_variable_get(:@baseline)&.fetch(pk, nil)
        raise MissingPrimaryKeyError, "Missing primary key for #{@model}" if id.nil?

        assignments = record.changes.to_h do |name, (_, value)|
          [name, target.bind(name, value)]
        end
        Arel::WriteCompiler.compile_update(
          table: target.table_name,
          assignments:,
          where: {pk => target.bind(pk, id, assignment: false)},
          returning: [Arel.sql("*")]
        )
      end

      def execute(adapter, compiled)
        adapter.execute(compiled.sql, compiled.binds, category: :update)
      rescue ConstraintViolation => error
        # PostgreSQL can include the failing row in the driver's exception.
        safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
        raise safe, cause: nil
      end
    end
    private_constant :Updater
  end
end
