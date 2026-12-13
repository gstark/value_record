# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/bind_param.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

require "value_record/arel/nodes/node"
require "value_record/value_freezer"

module ValueRecord
  module Arel
    module Nodes
      class BindParam < Node
        attr_reader :value

        def initialize(value)
          @value = value
          super()
        end

        def hash
          [self.class, ValueEquality.hash_value(@value)].hash
        end

        def eql?(other)
          other.is_a?(BindParam) &&
            ValueEquality.eql?(@value, other.value)
        end
        alias_method :==, :eql?

        def nil?
          @value.nil?
        end

        def value_before_type_cast
          if @value.respond_to?(:value_before_type_cast)
            @value.value_before_type_cast
          else
            @value
          end
        end

        def infinite?
          @value.respond_to?(:infinite?) && @value.infinite?
        end

        def unboundable?
          @value.respond_to?(:unboundable?) && @value.unboundable?
        end
      end
    end
  end
end
