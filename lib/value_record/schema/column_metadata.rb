# frozen_string_literal: true

module ValueRecord
  module Schema
    ColumnMetadata = Data.define(
      :name, :position, :oid, :sql_type, :type_name, :type_modifier, :nullable,
      :default_sql, :identity, :generated, :generated_sql, :primary_key, :dimensions, :unique
    ) do
      def initialize(dimensions: 0, unique: nil, **attributes)
        super(dimensions:, unique:, **attributes.transform_values { |value| value.is_a?(String) ? -value : value })
      end

      alias_method :nullable?, :nullable
      alias_method :primary_key?, :primary_key

      def identity?
        !identity.nil?
      end

      def generated?
        !generated.nil?
      end

      def has_default?
        !default_sql.nil? || identity? || generated?
      end
    end
  end
end
