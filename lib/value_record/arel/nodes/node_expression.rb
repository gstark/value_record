# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/node_expression.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and omitted Arel::Math for minimal query tree.

require "value_record/arel/alias_predication"
require "value_record/arel/expressions"
require "value_record/arel/nodes/node"
require "value_record/arel/order_predications"
require "value_record/arel/predications"

module ValueRecord
  module Arel
    module Nodes
      class NodeExpression < Node
        include AliasPredication
        include Expressions
        include OrderPredications
        include Predications
      end
    end
  end
end
