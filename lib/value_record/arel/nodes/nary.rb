# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/nary.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and added deep clone in initialize_copy.

require "value_record/arel/nodes/node_expression"

module ValueRecord
  module Arel
    module Nodes
      class Nary < NodeExpression
        attr_reader :children

        def initialize(children)
          super()
          @children = children
        end

        def initialize_copy(other)
          super
          @children = @children.map(&:clone)
        end

        def left
          children.first
        end

        def right
          children[1]
        end

        def fetch_attribute(&block)
          children.any? && children.all? { |child| child.fetch_attribute(&block) }
        end

        def hash
          [self.class, children].hash
        end

        def eql?(other)
          self.class == other.class &&
            @children == other.children
        end
        alias_method :==, :eql?
      end

      And = Class.new(Nary)
      Or = Class.new(Nary)
    end
  end
end
