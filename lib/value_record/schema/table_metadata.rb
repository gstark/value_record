# frozen_string_literal: true

module ValueRecord
  module Schema
    TableMetadata = Data.define(:schema, :name, :relation_kind, :columns, :primary_key, :oid) do
      attr_reader :cache_token

      def initialize(schema:, name:, columns:, relation_kind:, primary_key:, oid: nil)
        @cache_token = Object.new.freeze
        frozen_columns = columns.dup.freeze
        @columns_by_name = frozen_columns.each_with_object({}) { |col, map| map[col.name] = col }.freeze
        super(schema: -schema, name: -name, columns: frozen_columns, relation_kind:, primary_key:, oid:)
      end

      def qualified_name
        "#{schema}.#{name}".freeze
      end

      def column_names
        columns.map(&:name).freeze
      end

      def column(name)
        @columns_by_name[name.is_a?(Symbol) ? name : name.to_sym]
      end

      def column!(name)
        column(name) || raise(KeyError, "Unknown column #{name.inspect}")
      end

      def view?
        relation_kind == :view || relation_kind == :materialized_view
      end
    end
  end
end
