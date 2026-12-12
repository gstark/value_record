# frozen_string_literal: true

module ValueRecord
  module Arel
    # Immutable local bind carrier replacing ActiveModel::Attribute in AST BindParam nodes.
    BindValue = Data.define(:name, :value, :type) do
      def self.wrap(value, name: nil, type: nil)
        if value.is_a?(self)
          resolved_name = name.nil? ? value.name : name
          resolved_type = type.nil? ? value.type : type
          return value if resolved_name == value.name && resolved_type.equal?(value.type)

          return value.with(name: resolved_name, type: resolved_type)
        end

        new(name: name, value: value, type: type)
      end

      def initialize(value:, name: nil, type: nil)
        super
      end

      def value_for_database
        if type.respond_to?(:serialize)
          type.serialize(value)
        else
          value
        end
      end

      def value_before_type_cast
        value
      end

      def nil?
        value.nil?
      end

      def infinite?
        value.respond_to?(:infinite?) && value.infinite?
      end

      def unboundable?
        return false if type.nil?

        type.respond_to?(:unboundable?) && type.unboundable?(value)
      end
    end
  end
end
