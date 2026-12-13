# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/visitors/to_sql.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, required an explicit quoter, bound writes and SQL expressions, and preserved IN arrays.

require "value_record/arel/bind_value"
require "value_record/arel/collectors/sql_string"
require "value_record/arel/nodes/binary"
require "value_record/arel/nodes/bind_param"
require "value_record/arel/nodes/bound_sql_literal"
require "value_record/arel/nodes/equality"
require "value_record/arel/nodes/grouping"
require "value_record/arel/nodes/in"
require "value_record/arel/nodes/matches"
require "value_record/arel/nodes/nary"
require "value_record/arel/nodes/sql_literal"
require "value_record/arel/nodes/unary"
require "value_record/arel/visitors/visitor"

module ValueRecord
  module Arel
    module Visitors
      class ToSql < Visitor
        def initialize(quoter, bind_literals: false, bind_casted_literals: false)
          raise ArgumentError, "A quoter context is required" if quoter.nil?

          super()
          @quoter = quoter
          @bind_literals = bind_literals
          @bind_casted_literals = bind_casted_literals
        end

        def compile(node, collector = Collectors::SQLString.new)
          accept(node, collector).value
        end

        private

        def visit_Arel_Nodes_DeleteStatement(o, collector)
          visit_write_target(o, collector, "DELETE FROM ")
          visit_write_wheres(o.wheres, collector)
          visit_returning(o, collector)
        end

        def visit_Arel_Nodes_UpdateStatement(o, collector)
          Nodes::UpdateStatement.validate_assignments!(o.values)
          visit_write_target(o, collector, "UPDATE ")
          collect_nodes_for(o.values, collector, " SET ")
          visit_write_wheres(o.wheres, collector)
          visit_returning(o, collector)
        end

        def visit_write_target(o, collector, prefix)
          if o.limit || o.offset || !o.orders.empty?
            raise ArgumentError, "ORDER BY, LIMIT and OFFSET are unsupported on writes"
          end

          collector.retryable = false
          collector << prefix
          visit(o.relation, collector)
        end

        def visit_write_wheres(wheres, collector)
          return if wheres.empty?

          # Bind literal predicates on writes without changing how a shared SELECT tree compiles.
          collector << " WHERE "
          visitor = @bind_literals ? self : (@bound_literal_visitor ||= self.class.new(@quoter, bind_literals: true))
          visitor.accept(Nodes::And.new(wheres), collector)
        end

        def visit_Arel_Nodes_InsertStatement(o, collector)
          collector.retryable = false
          collector << "INSERT INTO "
          visit(o.relation, collector)
          unless o.columns.empty?
            collector << " (" << column_names(o.columns, allow_star: false) << ")"
          end

          if o.values && !o.values.empty?
            raise ArgumentError, "INSERT requires a ValuesList" unless o.values.is_a?(Nodes::ValuesList)

            maybe_visit(o.values, collector)
          elsif o.select
            maybe_visit(o.select, collector)
          elsif o.columns.empty?
            collector << " DEFAULT VALUES"
          else
            raise ArgumentError, "INSERT columns require values"
          end
          visit_returning(o, collector)
        end

        def visit_Arel_Nodes_ValuesList(o, collector)
          collector << "VALUES "
          o.rows.each_with_index do |row, index|
            collector << ", " unless index.zero?
            collector << "("
            row.each_with_index do |value, i|
              collector << ", " unless i.zero?
              visit_write_value(value, collector)
            end
            collector << ")"
          end
          collector
        end

        def visit_write_value(value, collector)
          value = Nodes::BindParam.new(BindValue.wrap(value)) unless value.is_a?(Nodes::BindParam)
          visit(value, collector)
        end

        def column_names(columns, allow_star: true)
          columns.map do |column|
            if column.is_a?(Nodes::UnqualifiedColumn)
              quote_literal_column_name(column.name)
            else
              name = column.is_a?(Attributes::Attribute) ? column.name : column
              if allow_star && name.to_s == "*"
                "*"
              else
                quote_literal_column_name(name)
              end
            end
          end.join(", ")
        end

        def visit_returning(o, collector)
          collector << " RETURNING " << column_names(o.returning) unless o.returning.empty?
          collector
        end

        def visit_Arel_Nodes_Exists(o, collector)
          collector << "EXISTS ("
          visit(o.expressions, collector) << ")"
        end

        def visit_Arel_Nodes_Casted(o, collector)
          val = o.value_for_database
          if @bind_literals || @bind_casted_literals
            raise TypeError, "cannot bind Complex value" if val.is_a?(Complex)

            return visit_write_value(val, collector)
          end

          collector.preparable = false
          collector << quote(val).to_s
        end
        alias_method :visit_Arel_Nodes_Quoted, :visit_Arel_Nodes_Casted

        def visit_Arel_Nodes_True(_o, collector)
          collector << "TRUE"
        end

        def visit_Arel_Nodes_False(_o, collector)
          collector << "FALSE"
        end

        def subquery_visitor
          @subquery_visitor ||= self.class.new(@quoter, bind_literals: false, bind_casted_literals: true)
        end

        def visit_Arel_Nodes_SelectStatement(o, collector)
          return subquery_visitor.accept(o, collector) if @bind_literals

          if o.with
            collector = visit(o.with, collector)
            collector << " "
          end

          collector = o.cores.inject(collector) do |c, x|
            visit_Arel_Nodes_SelectCore(x, c)
          end

          unless o.orders.empty?
            collector << " ORDER BY "
            o.orders.each_with_index do |x, i|
              collector << ", " unless i == 0
              collector = visit(x, collector)
            end
          end

          visit_Arel_Nodes_SelectOptions(o, collector)
        end

        def visit_Arel_Nodes_SelectOptions(o, collector)
          collector = maybe_visit(o.limit, collector)
          collector = maybe_visit(o.offset, collector)
          maybe_visit(o.lock, collector)
        end

        def visit_Arel_Nodes_SelectCore(o, collector)
          return subquery_visitor.accept(o, collector) if @bind_literals

          collector << "SELECT"

          collector = maybe_visit(o.set_quantifier, collector)
          collect_nodes_for(o.projections, collector, " ")

          if o.source && !o.source.empty?
            collector << " FROM "
            collector = visit(o.source, collector)
          end

          collect_nodes_for(o.wheres, collector, " WHERE ", " AND ")
          collect_nodes_for(o.groups, collector, " GROUP BY ")
          collect_nodes_for(o.havings, collector, " HAVING ", " AND ")
          collect_nodes_for(o.windows, collector, " WINDOW ")

          collector
        end

        def collect_nodes_for(nodes, collector, spacer, connector = ", ")
          return if nodes.empty?

          collector << spacer
          inject_join(nodes, collector, connector)
        end

        def visit_Arel_Nodes_Bin(o, collector)
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_Distinct(_o, collector)
          collector << "DISTINCT"
        end

        def visit_Arel_Nodes_DistinctOn(_o, _collector)
          raise NotImplementedError, "DISTINCT ON not implemented for this visitor"
        end

        def visit_Arel_Nodes_Lateral(o, collector)
          collector << "LATERAL "
          if o.expr.is_a?(Nodes::SelectStatement)
            collector << "("
            visit(o.expr, collector) << ")"
          else
            visit(o.expr, collector)
          end
        end

        def visit_Arel_Nodes_Offset(o, collector)
          collector << "OFFSET "
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_Limit(o, collector)
          collector << "LIMIT "
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_Lock(o, collector)
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_Grouping(o, collector)
          if o.expr.is_a?(Nodes::Grouping)
            visit(o.expr, collector)
          else
            collector << "("
            visit(o.expr, collector) << ")"
          end
        end

        def visit_Arel_SelectManager(o, collector)
          collector << "("
          visit(o.ast, collector) << ")"
        end

        def visit_Arel_Nodes_Ascending(o, collector)
          visit(o.expr, collector) << " ASC"
        end

        def visit_Arel_Nodes_Descending(o, collector)
          visit(o.expr, collector) << " DESC"
        end

        def visit_Arel_Nodes_NullsFirst(o, collector)
          visit(o.expr, collector)
          collector << " NULLS FIRST"
        end

        def visit_Arel_Nodes_NullsLast(o, collector)
          visit(o.expr, collector)
          collector << " NULLS LAST"
        end

        def visit_Arel_Nodes_Group(o, collector)
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_NamedFunction(o, collector)
          collector.retryable = false
          collector << o.name.to_s
          collector << "("
          collector << "DISTINCT " if o.distinct
          inject_join(o.expressions, collector, ", ") << ")"
        end

        def visit_Arel_Nodes_Count(o, collector)
          aggregate("COUNT", o, collector)
        end

        def visit_Arel_Nodes_Sum(o, collector)
          aggregate("SUM", o, collector)
        end

        def visit_Arel_Nodes_Max(o, collector)
          aggregate("MAX", o, collector)
        end

        def visit_Arel_Nodes_Min(o, collector)
          aggregate("MIN", o, collector)
        end

        def visit_Arel_Nodes_Avg(o, collector)
          aggregate("AVG", o, collector)
        end

        def visit_Arel_Nodes_TableAlias(o, collector)
          collector = visit(o.relation, collector)
          collector << " "
          collector << quote_alias_name(o.name)
        end

        def visit_Arel_Nodes_Between(o, collector)
          collector = visit_operand(o.left, collector)
          collector << " BETWEEN "
          if o.right.is_a?(Nodes::And) && o.right.children.size == 2
            collector = visit_operand(o.right.children[0], collector)
            collector << " AND "
            visit_operand(o.right.children[1], collector)
          else
            visit(o.right, collector)
          end
        end

        def visit_Arel_Nodes_GreaterThanOrEqual(o, collector)
          visit_ordered_comparison(o, collector, " >= ", "1=0", "1=1")
        end

        def visit_Arel_Nodes_GreaterThan(o, collector)
          visit_ordered_comparison(o, collector, " > ", "1=0", "1=1")
        end

        def visit_Arel_Nodes_LessThanOrEqual(o, collector)
          visit_ordered_comparison(o, collector, " <= ", "1=1", "1=0")
        end

        def visit_Arel_Nodes_LessThan(o, collector)
          visit_ordered_comparison(o, collector, " < ", "1=1", "1=0")
        end

        def visit_Arel_Nodes_Matches(o, collector)
          visit_match(o, collector, " LIKE ")
        end

        def visit_Arel_Nodes_DoesNotMatch(o, collector)
          visit_match(o, collector, " NOT LIKE ")
        end

        def visit_Arel_Nodes_JoinSource(o, collector)
          if o.left
            collector = visit(o.left, collector)
          end
          if o.right.any?
            collector << " " if o.left
            collector = inject_join(o.right, collector, " ")
          end
          collector
        end

        def visit_Arel_Nodes_StringJoin(o, collector)
          visit(o.left, collector)
        end

        def visit_Arel_Nodes_FullOuterJoin(o, collector)
          visit_join(o, collector, "FULL OUTER JOIN ")
        end

        def visit_Arel_Nodes_OuterJoin(o, collector)
          visit_join(o, collector, "LEFT OUTER JOIN ")
        end

        def visit_Arel_Nodes_RightOuterJoin(o, collector)
          visit_join(o, collector, "RIGHT OUTER JOIN ")
        end

        def visit_Arel_Nodes_InnerJoin(o, collector)
          visit_join(o, collector, "INNER JOIN ")
        end

        def visit_Arel_Nodes_On(o, collector)
          collector << "ON "
          visit(o.expr, collector)
        end

        def visit_Arel_Nodes_Not(o, collector)
          collector << "NOT ("
          visit(o.expr, collector) << ")"
        end

        def visit_Arel_Table(o, collector)
          if o.name.is_a?(Nodes::Node)
            visit(o.name, collector)
          else
            collector << quote_table_name(o.name)
          end

          if o.table_alias
            collector << " " << quote_alias_name(o.table_alias)
          end

          collector
        end

        def visit_Arel_Nodes_In(o, collector)
          visit_in_predicate(o, collector, " IN (", "1=0")
        end

        def visit_Arel_Nodes_NotIn(o, collector)
          visit_in_predicate(o, collector, " NOT IN (", "1=1")
        end

        def visit_Arel_Nodes_And(o, collector)
          inject_join(o.children, collector, " AND ")
        end

        def visit_Arel_Nodes_Or(o, collector)
          inject_join(o.children, collector, " OR ")
        end

        def visit_Arel_Nodes_UnqualifiedColumn(o, collector)
          collector << quote_literal_column_name(o.name)
        end

        def visit_Arel_Nodes_Assignment(o, collector)
          visit(o.left, collector) << " = "
          visit_write_value(o.right, collector)
        end

        def visit_Arel_Nodes_Equality(o, collector)
          visit_equality(o, collector, " = ", " IS NULL", "1=0")
        end

        def visit_Arel_Nodes_IsNotDistinctFrom(o, collector)
          visit_distinct_from(o, collector, " IS NULL", " = 0")
        end

        def visit_Arel_Nodes_IsDistinctFrom(o, collector)
          visit_distinct_from(o, collector, " IS NOT NULL", " = 1")
        end

        def visit_Arel_Nodes_NotEqual(o, collector)
          visit_equality(o, collector, " != ", " IS NOT NULL", "1=1")
        end

        def visit_Arel_Nodes_As(o, collector)
          collector = visit(o.left, collector)
          collector << " AS "
          case o.right
          when Nodes::SqlLiteral
            visit(o.right, collector)
          when String, Symbol
            collector << quote_literal_column_name(o.right)
          else
            visit(o.right, collector)
          end
        end

        def visit_Arel_Attributes_Attribute(o, collector)
          table_sql = if o.relation.is_a?(Nodes::TableAlias)
            quote_alias_name(o.relation.name)
          elsif o.relation.table_alias
            quote_alias_name(o.relation.table_alias)
          else
            quote_table_name(o.relation.name)
          end
          collector << table_sql << "." << quote_literal_column_name(o.name)
        end

        BIND_BLOCK = proc { "?" }
        private_constant :BIND_BLOCK

        def bind_block
          BIND_BLOCK
        end

        def visit_Arel_Nodes_BindParam(o, collector)
          collector.add_bind(o.value, &bind_block)
        end

        def visit_Arel_Nodes_BoundSqlLiteral(o, collector)
          collector.retryable = false
          o.parts.each do |part|
            if part.is_a?(BindValue)
              collector.add_bind(part, &bind_block)
            else
              collector << part
            end
          end
          collector
        end

        def visit_Arel_Nodes_SqlLiteral(o, collector)
          return collector << "*" if @bind_literals && o.to_s == "*"
          return visit_write_value(o, collector) if @bind_literals

          collector.preparable = false
          collector.retryable &&= o.retryable
          collector << o.to_s
        end

        def visit_Integer(o, collector)
          return visit_write_value(o, collector) if @bind_literals

          collector << o.to_s
        end

        def unsupported(o, _collector)
          raise UnsupportedVisitError.new(o)
        end

        alias_method :visit_BigDecimal, :unsupported
        alias_method :visit_Class, :unsupported
        alias_method :visit_Date, :unsupported
        alias_method :visit_DateTime, :unsupported
        alias_method :visit_FalseClass, :unsupported
        alias_method :visit_Float, :unsupported
        alias_method :visit_Hash, :unsupported
        alias_method :visit_NilClass, :unsupported
        alias_method :visit_String, :unsupported
        alias_method :visit_Symbol, :unsupported
        alias_method :visit_Time, :unsupported
        alias_method :visit_TrueClass, :unsupported

        def visit_Array(o, collector)
          inject_join(o, collector, ", ")
        end
        alias_method :visit_Set, :visit_Array

        def quote(value)
          return value if value.is_a?(Nodes::SqlLiteral)

          @quoter.quote(value)
        end

        def quote_table_name(name)
          return name if name.is_a?(Nodes::SqlLiteral)

          @quoter.quote_table_name(name)
        end

        def quote_column_name(name)
          return name if name.is_a?(Nodes::SqlLiteral)

          @quoter.quote_column_name(name)
        end

        def quote_literal_column_name(name)
          return name if name.is_a?(Nodes::SqlLiteral)

          str = name.is_a?(Symbol) ? name.name : name.to_s
          quoted = @quoter.quote_column_name(str)
          (str == "*" && quoted == "*") ? '"*"' : quoted
        end

        def quote_alias_name(name)
          return name if name.is_a?(Nodes::SqlLiteral)

          str = name.is_a?(Symbol) ? name.name : name.to_s
          return quote_literal_column_name(str) if str.include?(".") || str == "*"

          @quoter.quote_table_name(str)
        end

        def maybe_visit(thing, collector)
          return collector unless thing

          collector << " "
          visit(thing, collector)
        end

        def inject_join(list, collector, join_str)
          # AND binds tighter than OR, so an ungrouped OR (bare, wrapped in a
          # single-child AND, or inside a raw fragment) would let one branch
          # bypass an adjacent AND predicate.
          group_predicates = join_str == " AND " && list.size > 1
          list.each_with_index do |x, i|
            collector << join_str unless i == 0
            if group_predicates && needs_and_grouping?(x)
              collector << "("
              collector = visit(x, collector) << ")"
            else
              collector = visit(x, collector)
            end
          end
          collector
        end

        def needs_and_grouping?(node)
          case node
          when Nodes::BoundSqlLiteral, Nodes::Or
            true
          when Nodes::SqlLiteral
            !@bind_literals
          when Nodes::And
            node.children.size == 1 && needs_and_grouping?(node.children.first)
          else
            false
          end
        end

        def unboundable?(value)
          case value
          when Nodes::BindParam
            inner = value.value
            inner.is_a?(BindValue) ? inner.unboundable? : (inner.respond_to?(:unboundable?) && inner.unboundable?)
          when Nodes::Casted, Nodes::Quoted, Integer, String, Symbol, nil, true, false
            false
          else
            value.respond_to?(:unboundable?) && value.unboundable?
          end
        end

        def visit_operand(node, collector)
          if needs_operand_grouping?(node)
            collector << "("
            visit(node, collector) << ")"
          else
            visit(node, collector)
          end
        end

        def needs_operand_grouping?(node)
          case node
          when Nodes::And, Nodes::Or
            return needs_operand_grouping?(node.children.first) if node.children.size == 1

            true
          when Nodes::BoundSqlLiteral,
            Nodes::Not,
            Nodes::Equality,
            Nodes::NotEqual,
            Nodes::In,
            Nodes::NotIn,
            Nodes::Between,
            Nodes::Matches,
            Nodes::DoesNotMatch,
            Nodes::IsDistinctFrom,
            Nodes::IsNotDistinctFrom,
            Nodes::GreaterThan,
            Nodes::GreaterThanOrEqual,
            Nodes::LessThan,
            Nodes::LessThanOrEqual
            true
          else
            false
          end
        end

        def infix_value(o, collector, value)
          collector = visit(o.left, collector)
          collector << value
          visit(o.right, collector)
        end

        def infix_operand_value(o, collector, value)
          collector = visit_operand(o.left, collector)
          collector << value
          visit_operand(o.right, collector)
        end

        def visit_ordered_comparison(o, collector, operator, positive_sql, negative_sql)
          case unboundable?(o.right)
          when 1 then return collector << positive_sql
          when -1 then return collector << negative_sql
          end

          infix_operand_value(o, collector, operator)
        end

        def visit_match(o, collector, operator)
          collector = infix_operand_value(o, collector, operator)
          if o.escape
            collector << " ESCAPE "
            visit_operand(o.escape, collector)
          else
            collector
          end
        end

        def visit_join(o, collector, keyword)
          collector << keyword
          collector = visit(o.left, collector)
          if o.right
            collector << " "
            visit(o.right, collector)
          else
            collector
          end
        end

        def visit_in_predicate(o, collector, operator, empty_sql)
          values = o.right

          if values.is_a?(Array)
            collector.preparable = false
            if values.any? { |value| unboundable?(value) }
              values = values.reject { |value| unboundable?(value) }
            end
            return collector << empty_sql if values.empty?

            visit_operand(o.left, collector) << operator
            if values.all? { |value| value.instance_of?(Nodes::BindParam) }
              values.each_with_index do |param, index|
                collector << ", " unless index == 0
                collector.add_bind(param.value, &bind_block)
              end
              return collector << ")"
            end
            return visit(values, collector) << ")"
          end

          visit_operand(o.left, collector) << operator
          visit(values, collector) << ")"
        end

        def visit_equality(o, collector, operator, null_sql, unboundable_sql)
          right = o.right
          return collector << unboundable_sql if unboundable?(right)

          collector = visit_operand(o.left, collector)
          if right.nil?
            collector << null_sql
          else
            collector << operator
            visit_operand(right, collector)
          end
        end

        def visit_distinct_from(o, collector, null_sql, result_sql)
          if o.right.nil?
            visit_operand(o.left, collector) << null_sql
          else
            is_distinct_from(o, collector) << result_sql
          end
        end

        def aggregate(name, o, collector)
          collector << "#{name}("
          collector << "DISTINCT " if o.distinct
          inject_join(o.expressions, collector, ", ") << ")"
        end

        def is_distinct_from(o, collector)
          collector << "CASE WHEN "
          collector = visit_operand(o.left, collector)
          collector << " = "
          collector = visit_operand(o.right, collector)
          collector << " OR ("
          collector = visit_operand(o.left, collector)
          collector << " IS NULL AND "
          collector = visit_operand(o.right, collector)
          collector << " IS NULL)"
          collector << " THEN 0 ELSE 1 END"
        end
      end
    end
  end
end
