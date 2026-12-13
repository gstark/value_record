# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/unary.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, kept core unary subclasses, and added deep clone in initialize_copy.

require "value_record/arel/nodes/node_expression"
require "value_record/value_freezer"

module ValueRecord
  module Arel
    module Nodes
      class Unary < NodeExpression
        attr_accessor :expr
        alias_method :value, :expr

        def initialize(expr)
          super()
          @expr = expr
        end

        def initialize_copy(other)
          super
          @expr = @expr.clone
        end

        def hash
          [self.class, ValueEquality.hash_value(@expr)].hash
        end

        def eql?(other)
          self.class == other.class &&
            ValueEquality.eql?(@expr, other.expr)
        end
        alias_method :==, :eql?
      end

      %w[
        Bin
        DistinctOn
        Group
        Lateral
        Limit
        Lock
        Not
        Offset
        On
      ].each do |name|
        const_set(name, Class.new(Unary))
      end
    end
  end
end
