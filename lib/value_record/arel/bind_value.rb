# frozen_string_literal: true

require "value_record/value_freezer"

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

      def eql?(other)
        other.instance_of?(self.class) &&
          name.eql?(other.name) &&
          type.eql?(other.type) &&
          ValueEquality.eql?(value, other.value)
      end
      alias_method :==, :eql?

      def hash
        [self.class, name, type, ValueEquality.hash_value(value)].hash
      end

      def self.serialize_value(type, value, name = nil)
        if (defined?(Types) && Types.trusted_builtin_codec?(type)) || accepts_field_keyword?(type)
          type.serialize(value, field: name&.to_sym)
        else
          type.serialize(value)
        end
      end

      def self.accepts_field_keyword?(type)
        type.method(:serialize).parameters.any? do |param_type, param_name|
          param_type == :keyrest || ((param_type == :key || param_type == :keyreq) && param_name == :field)
        end
      end
      private_class_method :accepts_field_keyword?

      def value_for_database
        if type.respond_to?(:serialize)
          self.class.serialize_value(type, value, name)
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
