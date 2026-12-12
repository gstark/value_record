# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/alias_predication.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

module ValueRecord
  module Arel
    module AliasPredication
      def as(other)
        other = other.name if other.is_a?(Symbol)

        Nodes::As.new(self, Nodes::SqlLiteral.new(other, retryable: true))
      end
    end
  end
end
