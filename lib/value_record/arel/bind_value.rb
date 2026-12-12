# frozen_string_literal: true

module ValueRecord
  module Arel
    # Immutable local bind carrier replacing ActiveModel::Attribute in AST BindParam nodes.
    BindValue = Data.define(:name, :value, :type) do
      def self.wrap(value, name: nil, type: nil)
        if value.is_a?(self)
          return value if name.nil? && type.nil?

          return value.with(
            name: name.nil? ? value.name : name,
            type: type.nil? ? value.type : type
          )
        end

        new(name: name, value: value, type: type)
      end

      def initialize(value:, name: nil, type: nil)
        super(name: name, value: value, type: type)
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
        if type.respond_to?(:unboundable?)
          type.unboundable?(value)
        else
          false
        end
      end
    end
  end
end
