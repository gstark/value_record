# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/binary.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and kept minimal binary comparison and join base nodes.

require "value_record/arel/nodes/node_expression"

module ValueRecord
  module Arel
    module Nodes
      class Binary < NodeExpression
        attr_accessor :left, :right

        def initialize(left, right)
          super()
          @left = left
          @right = right
        end

        def initialize_copy(other)
          super
          @left = deep_clone_operand(@left) if @left
          @right = deep_clone_operand(@right) if @right
        end

        def hash
          [self.class, @left, @right].hash
        end

        def eql?(other)
          self.class == other.class &&
            @left == other.left &&
            @right == other.right
        end
        alias_method :==, :eql?

        private

        def deep_clone_operand(operand)
          if operand.is_a?(Array)
            operand.map { |element| deep_clone_operand(element) }
          else
            operand.clone
          end
        end
      end

      module FetchAttribute
        def fetch_attribute(&)
          if left.is_a?(Attributes::Attribute)
            yield left
          elsif right.is_a?(Attributes::Attribute)
            yield right
          end
        end
      end

      class As < Binary
      end

      class Between < Binary
        include FetchAttribute
      end

      class GreaterThan < Binary
        include FetchAttribute

        def invert
          Nodes::LessThanOrEqual.new(left, right)
        end
      end

      class GreaterThanOrEqual < Binary
        include FetchAttribute

        def invert
          Nodes::LessThan.new(left, right)
        end
      end

      class LessThan < Binary
        include FetchAttribute

        def invert
          Nodes::GreaterThanOrEqual.new(left, right)
        end
      end

      class LessThanOrEqual < Binary
        include FetchAttribute

        def invert
          Nodes::GreaterThan.new(left, right)
        end
      end

      class IsDistinctFrom < Binary
        include FetchAttribute

        def invert
          Nodes::IsNotDistinctFrom.new(left, right)
        end
      end

      class IsNotDistinctFrom < Binary
        include FetchAttribute

        def invert
          Nodes::IsDistinctFrom.new(left, right)
        end
      end

      class NotEqual < Binary
        include FetchAttribute

        def invert
          Nodes::Equality.new(left, right)
        end
      end

      class NotIn < Binary
        include FetchAttribute

        def invert
          Nodes::In.new(left, right)
        end
      end

      %w[
        Assignment
        Join
      ].each do |name|
        const_set(name, Class.new(Binary))
      end
    end
  end
end
