# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/values_list.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and deep-cloned rows.

require "value_record/arel/nodes/unary"

module ValueRecord
  module Arel
    module Nodes
      class ValuesList < Unary
        alias_method :rows, :expr

        def initialize_copy(other)
          super
          @expr = rows.map { |row| row.map(&:clone) }
        end

        def empty?
          rows.empty?
        end
      end
    end
  end
end
