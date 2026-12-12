# frozen_string_literal: true

require "value_record/errors"
require "value_record/projection"
require "value_record/types"

module ValueRecord
  class DuplicateColumnError < Error
    attr_reader :duplicates

    def initialize(duplicates)
      @duplicates = duplicates.freeze
      super("Duplicate column labels: #{duplicates.join(", ")}")
    end
  end

  class IncompleteRecordError < Error
    attr_reader :missing_columns, :extra_columns

    def initialize(missing_columns:, extra_columns:)
      @missing_columns = missing_columns.freeze
      @extra_columns = extra_columns.freeze
      super("Record column mismatch (missing: #{missing_columns.inspect}, extra: #{extra_columns.inspect})")
    end
  end

  class RowMapper
    def initialize(model: nil, table_metadata: nil, registry: Types.default_registry, mode: :auto)
      raise ArgumentError, "Invalid mapping mode: #{mode.inspect}" unless %i[auto record projection].include?(mode)
      if mode == :record && !(model && table_metadata)
        raise ArgumentError, "Record mode requires model and table_metadata"
      end

      @mode = mode
      @model = model
      @table_metadata = table_metadata
      @columns = table_metadata ? table_metadata.columns.to_h { |column| [column.name, column] } : {}
      @names = @columns.keys
      @registry = registry
    end

    def map(result)
      record, plan = build_plan(result)
      if record && (!@model.schema_loaded? || @model.members != @names)
        @model.bind_schema(@names, primary_key: @table_metadata.primary_key, types: plan.transform_values(&:last))
      end

      result.rows.map do |row|
        attributes = {}
        plan.each do |name, (index, codec)|
          attributes[name] = codec.deserialize(row.fetch(index), field: name)
        end
        if record
          @model.send(:instantiate_snapshot, attributes, persisted: true)
        else
          Projection.new(attributes)
        end
      end.freeze
    end

    private

    def build_plan(result)
      selected = result.columns.map(&:to_sym)
      indices = selected.each_with_index.to_h
      if indices.size != selected.size
        duplicates = selected.tally.select { |_, count| count > 1 }.keys
        raise DuplicateColumnError.new(duplicates.map(&:to_s))
      end

      record = map_record?(selected)
      names = record ? @names : selected
      plan = names.to_h do |name|
        index = indices.fetch(name)
        [name, [index, codec_for(name, result.column_types[index].oid)]]
      end
      [record, plan]
    end

    def map_record?(selected)
      return false if @mode == :projection || !@model || !@table_metadata
      return true if selected.size == @columns.size && selected.all? { |name| @columns.key?(name) }
      return false if @mode == :auto

      raise IncompleteRecordError.new(missing_columns: @names - selected, extra_columns: selected - @names)
    end

    def codec_for(name, oid)
      column = @columns[name]
      return @registry.for_column(column) if column && column.oid == oid

      @registry.resolve!(oid:)
    end
  end
end
