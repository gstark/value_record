# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/alias_predication.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

module ValueRecord
  module Arel
    module AliasPredication
      def as(other)
        return Nodes::As.new(self, other) if other.is_a?(Nodes::SqlLiteral)

        name = other.is_a?(Symbol) ? other.name : other.to_s
        alias_node = if Quoter.unquoted_identifier?(name)
          Nodes::SqlLiteral.new(name, retryable: true)
        else
          Nodes::UnqualifiedColumn.new(other.is_a?(Symbol) ? other : name.to_sym)
        end

        Nodes::As.new(self, alias_node)
      end
    end
  end
end
