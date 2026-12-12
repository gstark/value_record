# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/unqualified_column.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and removed the Active Record column lookup.

require "value_record/arel/nodes/unary"

module ValueRecord
  module Arel
    module Nodes
      class UnqualifiedColumn < Unary
        alias_method :attribute, :expr
        alias_method :attribute=, :expr=

        def relation
          attribute.relation
        end

        def name
          attribute.name
        end
      end
    end
  end
end
