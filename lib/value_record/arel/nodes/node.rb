# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/node.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and required an explicit visitor in #to_sql instead of Table.engine.

require "value_record/arel/factory_methods"

module ValueRecord
  module Arel
    module Nodes
      class Node
        include FactoryMethods

        def not
          Nodes::Not.new(self)
        end

        def or(right)
          Nodes::Grouping.new(Nodes::Or.new([self, right]))
        end

        def and(right)
          Nodes::And.new([self, right])
        end

        def invert
          Nodes::Not.new(self)
        end

        def to_sql(visitor = nil)
          unless visitor.respond_to?(:accept)
            raise ArgumentError, "A visitor responding to #accept is required to compile SQL"
          end

          collector = Collectors::SQLString.new
          visitor.accept(self, collector).value
        end

        def fetch_attribute(&)
        end

        def equality?
          false
        end
      end
    end
  end
end
