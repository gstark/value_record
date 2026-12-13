# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/predications.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, kept core comparison/membership/pattern predications, and exposed grouping/quoting helpers without ActiveSupport.

module ValueRecord
  module Arel
    module Predications
      def not_eq(other)
        Nodes::NotEqual.new(self, quoted_node(other))
      end

      def not_eq_any(others)
        grouping_any(:not_eq, others)
      end

      def not_eq_all(others)
        grouping_all(:not_eq, others)
      end

      def eq(other)
        Nodes::Equality.new(self, quoted_node(other))
      end

      def is_not_distinct_from(other)
        Nodes::IsNotDistinctFrom.new(self, quoted_node(other))
      end

      def is_distinct_from(other)
        Nodes::IsDistinctFrom.new(self, quoted_node(other))
      end

      def eq_any(others)
        grouping_any(:eq, others)
      end

      def eq_all(others)
        grouping_all(:eq, quoted_array(others))
      end

      def between(other)
        if unboundable?(other.begin) == 1 || unboundable?(other.end) == -1
          self.in([])
        elsif open_ended?(other.begin)
          if open_ended?(other.end)
            if infinity?(other.begin) == 1 || infinity?(other.end) == -1
              self.in([])
            else
              not_in([])
            end
          elsif other.exclude_end?
            lt(other.end)
          else
            lteq(other.end)
          end
        elsif open_ended?(other.end)
          gteq(other.begin)
        elsif other.exclude_end?
          gteq(other.begin).and(lt(other.end))
        elsif other.begin == other.end && !other.begin.nil?
          eq(other.begin)
        else
          left = quoted_node(other.begin)
          right = quoted_node(other.end)
          Nodes::Between.new(self, Nodes::And.new([left, right]))
        end
      end

      def in(other)
        if defined?(SelectManager) && other.is_a?(SelectManager)
          Nodes::In.new(self, other.ast)
        elsif other.is_a?(Range)
          between(other)
        elsif other.is_a?(Enumerable)
          Nodes::In.new(self, quoted_array(other))
        else
          Nodes::In.new(self, quoted_node(other))
        end
      end

      def in_any(others)
        grouping_any(:in, others)
      end

      def in_all(others)
        grouping_all(:in, others)
      end

      def not_between(other)
        if unboundable?(other.begin) == 1 || unboundable?(other.end) == -1
          not_in([])
        elsif open_ended?(other.begin)
          if open_ended?(other.end)
            if infinity?(other.begin) == 1 || infinity?(other.end) == -1
              not_in([])
            else
              self.in([])
            end
          elsif other.exclude_end?
            gteq(other.end)
          else
            gt(other.end)
          end
        elsif open_ended?(other.end)
          lt(other.begin)
        else
          left = lt(other.begin)
          right = if other.exclude_end?
            gteq(other.end)
          else
            gt(other.end)
          end
          left.or(right)
        end
      end

      def not_in(other)
        if defined?(SelectManager) && other.is_a?(SelectManager)
          Nodes::NotIn.new(self, other.ast)
        elsif other.is_a?(Range)
          not_between(other)
        elsif other.is_a?(Enumerable)
          Nodes::NotIn.new(self, quoted_array(other))
        else
          Nodes::NotIn.new(self, quoted_node(other))
        end
      end

      def not_in_any(others)
        grouping_any(:not_in, others)
      end

      def not_in_all(others)
        grouping_all(:not_in, others)
      end

      def matches(other, escape = nil, case_sensitive = false)
        Nodes::Matches.new(self, quoted_node(other), escape, case_sensitive)
      end

      def matches_any(others, escape = nil, case_sensitive = false)
        grouping_any(:matches, others, escape, case_sensitive)
      end

      def matches_all(others, escape = nil, case_sensitive = false)
        grouping_all(:matches, others, escape, case_sensitive)
      end

      def does_not_match(other, escape = nil, case_sensitive = false)
        Nodes::DoesNotMatch.new(self, quoted_node(other), escape, case_sensitive)
      end

      def does_not_match_any(others, escape = nil)
        grouping_any(:does_not_match, others, escape)
      end

      def does_not_match_all(others, escape = nil)
        grouping_all(:does_not_match, others, escape)
      end

      def gteq(right)
        Nodes::GreaterThanOrEqual.new(self, quoted_node(right))
      end

      def gteq_any(others)
        grouping_any(:gteq, others)
      end

      def gteq_all(others)
        grouping_all(:gteq, others)
      end

      def gt(right)
        Nodes::GreaterThan.new(self, quoted_node(right))
      end

      def gt_any(others)
        grouping_any(:gt, others)
      end

      def gt_all(others)
        grouping_all(:gt, others)
      end

      def lt(right)
        Nodes::LessThan.new(self, quoted_node(right))
      end

      def lt_any(others)
        grouping_any(:lt, others)
      end

      def lt_all(others)
        grouping_all(:lt, others)
      end

      def lteq(right)
        Nodes::LessThanOrEqual.new(self, quoted_node(right))
      end

      def lteq_any(others)
        grouping_any(:lteq, others)
      end

      def lteq_all(others)
        grouping_all(:lteq, others)
      end

      def quoted_array(others)
        others.map { |v| quoted_node(v) }
      end

      def grouping_any(method_id, others, *extras)
        nodes = others.map { |expr| public_send(method_id, expr, *extras) }
        return self.in([]) if nodes.empty?

        Nodes::Grouping.new(Nodes::Or.new(nodes))
      end

      def grouping_all(method_id, others, *extras)
        nodes = others.map { |expr| public_send(method_id, expr, *extras) }
        return not_in([]) if nodes.empty?

        Nodes::Grouping.new(Nodes::And.new(nodes))
      end

      def quoted_node(other)
        Nodes.build_quoted(other, self)
      end

      private

      def infinity?(value)
        value.respond_to?(:infinite?) && value.infinite?
      end

      def unboundable?(value)
        value.respond_to?(:unboundable?) && value.unboundable?
      end

      def open_ended?(value)
        # A bind can report nil? for SQL NULL and still be a range endpoint.
        value.equal?(nil) || infinity?(value) || unboundable?(value)
      end
    end
  end
end
