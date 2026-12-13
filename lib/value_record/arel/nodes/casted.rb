# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/casted.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and removed ActiveModel::Attribute reference in Nodes.build_quoted.

require "value_record/arel/nodes/node_expression"
require "value_record/arel/nodes/unary"

module ValueRecord
  module Arel
    module Nodes
      class Casted < NodeExpression
        attr_reader :value, :attribute
        alias_method :value_before_type_cast, :value

        def initialize(value, attribute)
          @value = value
          @attribute = attribute
          super()
        end

        def nil?
          value.nil?
        end

        def value_for_database
          if attribute.able_to_type_cast?
            attribute.type_cast_for_database(value)
          else
            value
          end
        end

        def hash
          [self.class, ValueEquality.hash_value(@value), @attribute].hash
        end

        def eql?(other)
          self.class == other.class &&
            ValueEquality.eql?(@value, other.value) &&
            @attribute.eql?(other.attribute)
        end
        alias_method :==, :eql?
      end

      class Quoted < Unary
        alias_method :value_for_database, :value
        alias_method :value_before_type_cast, :value

        def nil?
          value.nil?
        end

        def infinite?
          value.respond_to?(:infinite?) && value.infinite?
        end
      end

      def self.build_quoted(other, attribute = nil)
        case other
        when Nodes::Node, Attributes::Attribute, Table, Nodes::SqlLiteral
          other
        else
          if defined?(SelectManager) && other.is_a?(SelectManager)
            other
          elsif attribute.is_a?(Attributes::Attribute)
            Casted.new(other, attribute)
          else
            Quoted.new(other)
          end
        end
      end
    end
  end
end
