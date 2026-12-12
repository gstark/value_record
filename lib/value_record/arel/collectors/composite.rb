# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/collectors/composite.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and initialized preparable and retryable attributes.

module ValueRecord
  module Arel
    module Collectors
      class Composite
        attr_accessor :preparable
        attr_reader :retryable

        def initialize(left, right)
          @left = left
          @right = right
          @preparable = nil
          @retryable = true
        end

        def retryable=(retryable)
          left.retryable = retryable
          right.retryable = retryable
          @retryable = retryable
        end

        def <<(str)
          left << str
          right << str
          self
        end

        def add_bind(bind, &block)
          left.add_bind(bind, &block)
          right.add_bind(bind, &block)
          self
        end

        def add_binds(binds, proc_for_binds = nil, &block)
          left.add_binds(binds, proc_for_binds, &block)
          right.add_binds(binds, proc_for_binds, &block)
          self
        end

        def value
          [left.value, right.value]
        end

        private

        attr_reader :left, :right
      end
    end
  end
end
