# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/visitors/postgresql.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, inherited bound write statements, and handled raw nil in IS [NOT] DISTINCT FROM.

require "value_record/arel/visitors/to_sql"

module ValueRecord
  module Arel
    module Visitors
      class PostgreSQL < ToSql
        private

        def visit_Arel_Nodes_Matches(o, collector)
          visit_match(o, collector, o.case_sensitive ? " LIKE " : " ILIKE ")
        end

        def visit_Arel_Nodes_DoesNotMatch(o, collector)
          visit_match(o, collector, o.case_sensitive ? " NOT LIKE " : " NOT ILIKE ")
        end

        def visit_Arel_Nodes_DistinctOn(o, collector)
          collector << "DISTINCT ON ( "
          visit(o.expr, collector) << " )"
        end

        def visit_Arel_Nodes_InnerJoin(o, collector)
          return super if o.right

          collector << "CROSS JOIN "
          visit(o.left, collector)
        end

        def visit_Arel_Nodes_IsNotDistinctFrom(o, collector)
          visit_pg_distinct_from(o, collector, " IS NOT DISTINCT FROM ")
        end

        def visit_Arel_Nodes_IsDistinctFrom(o, collector)
          visit_pg_distinct_from(o, collector, " IS DISTINCT FROM ")
        end

        def visit_pg_distinct_from(o, collector, operator)
          collector = visit_operand(o.left, collector) << operator
          o.right.equal?(nil) ? (collector << "NULL") : visit_operand(o.right, collector)
        end

        BIND_BLOCK = proc { |i| "$#{i}" }
        private_constant :BIND_BLOCK

        def bind_block
          BIND_BLOCK
        end
      end
    end
  end
end
