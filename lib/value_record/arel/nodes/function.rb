# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/function.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and omitted WindowPredications/FilterPredications for minimal query tree.

require "value_record/arel/nodes/node_expression"

module ValueRecord
  module Arel
    module Nodes
      class Function < NodeExpression
        attr_accessor :expressions, :distinct

        def initialize(expr)
          super()
          @expressions = expr
          @distinct = false
        end

        def initialize_copy(other)
          super
          @expressions = @expressions.is_a?(Array) ? @expressions.map(&:clone) : @expressions.clone
        end

        def hash
          [self.class, @expressions, @distinct].hash
        end

        def eql?(other)
          self.class == other.class &&
            @expressions == other.expressions &&
            @distinct == other.distinct
        end
        alias_method :==, :eql?
      end

      %w[
        Avg
        Exists
        Max
        Min
        Sum
      ].each do |name|
        const_set(name, Class.new(Function))
      end
    end
  end
end
