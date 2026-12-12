# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/insert_statement.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, added RETURNING, and deep-cloned statement fields.

require "value_record/arel/nodes/node"

module ValueRecord
  module Arel
    module Nodes
      class InsertStatement < Node
        attr_accessor :relation, :columns, :values, :select, :returning

        def initialize(relation = nil)
          super()
          @relation = relation
          @columns = []
          @values = nil
          @select = nil
          @returning = []
        end

        def initialize_copy(other)
          super
          @relation = @relation&.clone
          @columns = @columns.map(&:clone)
          @values = @values&.clone
          @select = @select&.clone
          @returning = @returning.map(&:clone)
        end

        def hash
          [@relation, @columns, @values, @select, @returning].hash
        end

        def eql?(other)
          self.class == other.class &&
            @relation == other.relation &&
            @columns == other.columns &&
            @values == other.values &&
            @select == other.select &&
            @returning == other.returning
        end
        alias_method :==, :eql?
      end
    end
  end
end
