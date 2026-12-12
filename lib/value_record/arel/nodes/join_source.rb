# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/join_source.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and deep-cloned join elements in initialize_copy.

require "value_record/arel/nodes/binary"

module ValueRecord
  module Arel
    module Nodes
      class JoinSource < Binary
        def initialize(single_source, joinop = [])
          super
        end

        def initialize_copy(other)
          super
          @right = @right.map(&:clone)
        end

        def empty?
          !left && right.empty?
        end
      end
    end
  end
end
