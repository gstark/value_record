# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/terminal.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and extracted shared Terminal base class.

require "value_record/arel/nodes/node_expression"

module ValueRecord
  module Arel
    module Nodes
      class Terminal < NodeExpression
        def hash
          self.class.hash
        end

        def eql?(other)
          self.class == other.class
        end
        alias_method :==, :eql?
      end

      class Distinct < Terminal
      end
    end
  end
end
