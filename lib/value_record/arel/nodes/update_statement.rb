# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/update_statement.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, added RETURNING, and deep-cloned statement fields.

require "value_record/arel/nodes/node"

module ValueRecord
  module Arel
    module Nodes
      class UpdateStatement < Node
        def self.validate_assignments!(assignments)
          if assignments.nil? || assignments.empty?
            raise ArgumentError, "UPDATE requires at least one column assignment"
          end
        end

        attr_accessor :relation, :wheres, :values, :orders, :limit, :offset, :key, :returning

        def initialize(relation = nil)
          super()
          @relation = relation
          @wheres = []
          @values = []
          @orders = []
          @limit = nil
          @offset = nil
          @key = nil
          @returning = []
        end

        def initialize_copy(other)
          super
          @relation = @relation&.clone
          @wheres = @wheres.map(&:clone)
          @values = @values.map(&:clone)
          @orders = @orders.map(&:clone)
          @limit = @limit&.clone
          @offset = @offset&.clone
          @key = @key&.clone
          @returning = @returning.map(&:clone)
        end

        def hash
          [@relation, @wheres, @values, @orders, @limit, @offset, @key, @returning].hash
        end

        def eql?(other)
          self.class == other.class &&
            @relation == other.relation &&
            @wheres == other.wheres &&
            @values == other.values &&
            @orders == other.orders &&
            @limit == other.limit &&
            @offset == other.offset &&
            @key == other.key &&
            @returning == other.returning
        end
        alias_method :==, :eql?
      end
    end
  end
end
