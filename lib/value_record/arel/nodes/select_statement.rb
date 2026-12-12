# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/select_statement.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and deep-cloned limit, offset, lock, and with in initialize_copy.

require "value_record/arel/nodes/node_expression"
require "value_record/arel/nodes/select_core"

module ValueRecord
  module Arel
    module Nodes
      class SelectStatement < NodeExpression
        attr_reader :cores
        attr_accessor :limit, :orders, :lock, :offset, :with

        def initialize(relation = nil)
          super()
          @cores = [SelectCore.new(relation)]
          @orders = []
          @limit = nil
          @lock = nil
          @offset = nil
          @with = nil
        end

        def initialize_copy(other)
          super
          @cores = @cores.map(&:clone)
          @orders = @orders.map(&:clone)
          @limit = @limit&.clone
          @offset = @offset&.clone
          @lock = @lock&.clone
          @with = @with&.clone
        end

        def hash
          [@cores, @orders, @limit, @lock, @offset, @with].hash
        end

        def eql?(other)
          self.class == other.class &&
            @cores == other.cores &&
            @orders == other.orders &&
            @limit == other.limit &&
            @lock == other.lock &&
            @offset == other.offset &&
            @with == other.with
        end
        alias_method :==, :eql?
      end
    end
  end
end
