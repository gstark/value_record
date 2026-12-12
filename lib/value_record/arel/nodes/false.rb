# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/false.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and inherited from Terminal.

require "value_record/arel/nodes/terminal"

module ValueRecord
  module Arel
    module Nodes
      class False < Terminal
      end
    end
  end
end
