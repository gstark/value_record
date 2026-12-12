# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/visitors/postgresql.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, omitted DML/UpdateStatement and unsupported node visitors, and handled raw nil cleanly in IS [NOT] DISTINCT FROM.

require "value_record/arel/visitors/to_sql"

module ValueRecord
  module Arel
    module Visitors
      class PostgreSQL < ToSql
        private

        def visit_Arel_Nodes_Matches(o, collector)
          op = o.case_sensitive ? " LIKE " : " ILIKE "
          collector = infix_value(o, collector, op)
          if o.escape
            collector << " ESCAPE "
            visit(o.escape, collector)
          else
            collector
          end
        end

        def visit_Arel_Nodes_DoesNotMatch(o, collector)
          op = o.case_sensitive ? " NOT LIKE " : " NOT ILIKE "
          collector = infix_value(o, collector, op)
          if o.escape
            collector << " ESCAPE "
            visit(o.escape, collector)
          else
            collector
          end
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
          collector = visit(o.left, collector)
          collector << " IS NOT DISTINCT FROM "
          if o.right.equal?(nil)
            collector << "NULL"
          else
            visit(o.right, collector)
          end
        end

        def visit_Arel_Nodes_IsDistinctFrom(o, collector)
          collector = visit(o.left, collector)
          collector << " IS DISTINCT FROM "
          if o.right.equal?(nil)
            collector << "NULL"
          else
            visit(o.right, collector)
          end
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
