# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/expressions.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and kept minimal aggregate expressions.

module ValueRecord
  module Arel
    module Expressions
      def count(distinct = false)
        Nodes::Count.new([self], distinct)
      end

      def sum
        Nodes::Sum.new([self])
      end

      def maximum
        Nodes::Max.new([self])
      end

      def minimum
        Nodes::Min.new([self])
      end

      def average
        Nodes::Avg.new([self])
      end
    end
  end
end
