# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/sql_literal.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and omitted Fragments concatenation for minimal query tree.

require "value_record/arel/alias_predication"
require "value_record/arel/expressions"
require "value_record/arel/order_predications"
require "value_record/arel/predications"

module ValueRecord
  module Arel
    module Nodes
      class SqlLiteral < String
        include AliasPredication
        include Expressions
        include OrderPredications
        include Predications

        attr_reader :retryable

        def initialize(string, retryable: false)
          @retryable = retryable
          super(string)
        end

        def encode_with(coder)
          coder.scalar = to_s
        end

        def fetch_attribute(&)
        end
      end
    end
  end
end
