# frozen_string_literal: true

module ValueRecord
  module Schema
    ColumnMetadata = Data.define(
      :name, :position, :oid, :sql_type, :type_name, :type_modifier, :nullable,
      :default_sql, :identity, :generated, :generated_sql, :primary_key, :dimensions, :unique, :base_sql_type
    ) do
      def initialize(dimensions: 0, unique: nil, base_sql_type: nil, **attributes)
        interned_base = base_sql_type.is_a?(String) ? -base_sql_type : base_sql_type
        super(
          dimensions:,
          unique:,
          base_sql_type: interned_base,
          **attributes.transform_values { |value| value.is_a?(String) ? -value : value }
        )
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
