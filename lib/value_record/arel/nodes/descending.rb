# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/descending.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

require "value_record/arel/nodes/ordering"

module ValueRecord
  module Arel
    module Nodes
      class Descending < Ordering
        def reverse
          Ascending.new(expr)
        end

        def direction
          :desc
        end

        def ascending?
          false
        end

        def descending?
          true
        end
      end
    end
  end
end
