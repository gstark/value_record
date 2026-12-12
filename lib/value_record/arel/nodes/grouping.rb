# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/grouping.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

require "value_record/arel/nodes/unary"

module ValueRecord
  module Arel
    module Nodes
      class Grouping < Unary
        def fetch_attribute(&block)
          expr.fetch_attribute(&block)
        end
      end
    end
  end
end
