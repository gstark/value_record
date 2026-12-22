# frozen_string_literal: true

require "value_record/arel"
require "value_record/relation/where_clause"

module ValueRecord
  class Relation
    module QueryCombinators
      SUPPORTED_CLAUSES = {
        where: :where_clause,
        select: :select_values,
        joins: :joins_values,
        includes: :includes_values,
        preload: :preload_values,
        group: :group_values,
        having: :having_clause,
        order: :order_values,
        lock: :lock_value,
        limit: :limit_value,
        offset: :offset_value,
        distinct: :distinct_value
      }.freeze
      STRUCTURAL_CLAUSES = {
        lock: :lock_value,
        limit: :limit_value,
        order: :order_values,
        select: :select_values,
        offset: :offset_value,
        distinct: :distinct?,
        joins: :joins_values,
        includes: :includes_values,
        preload: :preload_values,
        group: :group_values,
        having: :having_clause
      }.freeze
      private_constant :SUPPORTED_CLAUSES, :STRUCTURAL_CLAUSES

      def none
        return self if null_relation?

        with_state(@state.with(null_relation: true))
      end

      def or(other)
        validate_combinable_relation!(other, :or)
        check_structural_compatibility!(other, :or)

        if null_relation? != other.null_relation?
          return null_relation? ? with_state(other.state) : self
        end

        combine_predicates(other, null_relation: null_relation?, &:or)
      end

      def and(other)
        validate_combinable_relation!(other, :and)
        check_structural_compatibility!(other, :and)

        combine_predicates(other, null_relation: null_relation? || other.null_relation?, &:+)
      end

      # A foreign scope must target one explicit join. Only the base relation
      # can specify projections and join paths.
      def merge(other)
        validate_relation!(other, :merge)
        same_source = same_source?(other)
        incoming = same_source ? other.state : foreign_scope_state(other)
        combined_joins = join_builder.combine(joins_values, incoming.joins_values)
        if same_source && !incoming.joins_values.empty?
          incoming = remap_merged_join_aliases(incoming, combined_joins)
        end

        merged_where = freeze_where_clause(@state.where_clause.merge(incoming.where_clause))
        merged_selects = incoming.select_values.empty? ? select_values : (select_values + incoming.select_values).uniq
        merged_includes = EagerLoadSpec.combine(includes_values, incoming.includes_values)
        merged_preloads = EagerLoadSpec.combine(preload_values, incoming.preload_values)
        merged_groups = incoming.group_values.empty? ? group_values : (group_values + incoming.group_values).uniq
        merged_having = freeze_where_clause(@state.having_clause.merge(incoming.having_clause))
        merged_orders = incoming.order_values.empty? ? order_values : (order_values + incoming.order_values)

        with_state(
          @state.with(
            where_clause: merged_where,
            select_values: merged_selects,
            joins_values: combined_joins,
            includes_values: merged_includes,
            preload_values: merged_preloads,
            group_values: merged_groups,
            having_clause: merged_having,
            order_values: merged_orders,
            lock_value: incoming.lock_value || lock_value,
            limit_value: incoming.limit_value || limit_value,
            offset_value: incoming.offset_value || offset_value,
            distinct_value: incoming.distinct_value.nil? ? distinct_value : incoming.distinct_value,
            null_relation: null_relation? || incoming.null_relation
          )
        )
      end

      def rewhere(*args, **kwargs)
        conditions = extract_rewhere_conditions(args, kwargs)
        new_predicates = build_hash_predicates(conditions)
        new_clause = WhereClause.new(new_predicates)
        replaced_clause = @state.where_clause.except(*new_clause.extract_attributes) + new_clause

        with_state(@state.with(where_clause: replaced_clause))
      end

      def unscope(*clauses)
        raise ArgumentError, "unscope requires at least one clause" if clauses.empty?

        without_clauses(clauses, :unscope)
      end

      def except(*clauses)
        return self if clauses.empty?

        without_clauses(clauses, :except)
      end

      private

      def combine_predicates(other, null_relation:)
        if having_clause == other.having_clause
          combined = freeze_where_clause(yield(where_clause, other.where_clause))
          with_state(@state.with(where_clause: combined, null_relation:))
        else
          combined = freeze_where_clause(yield(having_clause, other.having_clause))
          with_state(@state.with(having_clause: combined, null_relation:))
        end
      end

      def without_clauses(clauses, method_name)
        changes = {}
        clauses.each do |clause|
          if method_name == :unscope && clause.is_a?(Hash)
            where = changes.fetch(:where_clause, where_clause)
            changes[:where_clause] = unscope_columns(where, clause)
          else
            reader = SUPPORTED_CLAUSES.fetch(clause) do
              raise ArgumentError, "unsupported #{method_name} clause: #{clause.inspect} (expected one of #{SUPPORTED_CLAUSES.keys.inspect})"
            end
            changes[reader] = QueryState.empty.public_send(reader)
          end
        end

        with_state(@state.with(**changes))
      end

      def unscope_columns(where, clause)
        raise ArgumentError, "unscope hash cannot be empty" if clause.empty?

        clause.each do |key, target|
          unless key == :where
            raise ArgumentError, "column-level unscope is only supported for :where, got #{key.inspect}"
          end

          where = where.except(*normalize_unscope_where_targets(target))
        end
        where
      end

      def validate_relation!(other, method_name)
        unless other.is_a?(Relation)
          raise ArgumentError, "You have passed #{other.class} object to ##{method_name}. Pass a ValueRecord::Relation object instead."
        end
      end

      def same_source?(other)
        @model == other.model && @table == other.table
      end

      def validate_combinable_relation!(other, method_name)
        validate_relation!(other, method_name)
        unless same_source?(other)
          raise ArgumentError, "Relation passed to ##{method_name} must be for the same model and table"
        end
      end

      def foreign_scope_state(other)
        join = joined_table(other.table.name)
        unless join
          raise ArgumentError, "For #merge, #{other.table.name.inspect} must be explicitly joined first unless both relations use the same model and table"
        end
        unless other.select_values.empty?
          raise ArgumentError, "cannot merge a foreign scope with select values"
        end
        unless other.joins_values.empty?
          raise ArgumentError, "cannot merge a foreign scope with joins"
        end
        unless other.includes_values.empty?
          raise ArgumentError, "cannot merge a foreign scope with includes"
        end
        unless other.preload_values.empty?
          raise ArgumentError, "cannot merge a foreign scope with preload"
        end
        return other.state if join.table == other.table

        predicates = other.where_clause.predicates.map { |node| qualify_node(node, other.table, join.table) }
        groups = other.group_values.map { |node| qualify_node(node, other.table, join.table) }
        havings = other.having_clause.predicates.map { |node| qualify_node(node, other.table, join.table) }
        orders = other.order_values.map { |node| qualify_node(node, other.table, join.table) }
        other.state.with(
          where_clause: WhereClause.new(predicates),
          group_values: groups,
          having_clause: WhereClause.new(havings),
          order_values: orders
        )
      end

      def remap_merged_join_aliases(incoming, combined_joins)
        by_path = combined_joins.to_h { |join| [join.path, join.table] }
        table_remap = {}
        incoming.joins_values.each do |join|
          new_table = by_path[join.path]
          table_remap[join.table] = new_table if new_table && new_table != join.table
        end
        return incoming if table_remap.empty?

        predicates = incoming.where_clause.predicates.map { |node| remap_tables(node, table_remap) }
        selects = incoming.select_values.map { |node| remap_tables(node, table_remap) }
        groups = incoming.group_values.map { |node| remap_tables(node, table_remap) }
        havings = incoming.having_clause.predicates.map { |node| remap_tables(node, table_remap) }
        orders = incoming.order_values.map { |node| remap_tables(node, table_remap) }
        incoming.with(
          where_clause: WhereClause.new(predicates),
          select_values: selects,
          group_values: groups,
          having_clause: WhereClause.new(havings),
          order_values: orders
        )
      end

      def remap_tables(node, table_remap)
        case node
        when Arel::Attributes::Attribute
          target = table_remap[node.relation]
          target ? target[node.name].freeze : node
        when Arel::Nodes::SelectStatement
          remaining = subquery_remap(node, table_remap)
          return NodeFreezer.freeze_node(node) if remaining.empty?

          NodeFreezer.copy_node(node) { |child| remap_tables(child, remaining) }
        when Arel::Nodes::BoundSqlLiteral, Arel::Nodes::SqlLiteral
          raise ArgumentError, "cannot merge literal SQL when joined table aliases are remapped"
        else
          NodeFreezer.copy_node(node) { |child| remap_tables(child, table_remap) }
        end
      end

      def subquery_remap(statement, table_remap)
        # A local alias hides its original table name, leaving that name available for correlation.
        sources = statement.cores.flat_map { |core| [core.from, *core.source.right.map(&:left)] }
        local_names = sources.filter_map do |source|
          case source
          when Arel::Table, Arel::Nodes::TableAlias
            (source.table_alias || source.name).to_s
          end
        end
        table_remap.reject { |table, _| local_names.include?((table.table_alias || table.name).to_s) }
      end

      def qualify_node(node, source, target)
        case node
        when Arel::Attributes::Attribute
          (node.relation == source) ? target[node.name].freeze : node
        when Arel::Nodes::SelectStatement, Arel::SelectManager
          remap_tables(node, {source => target})
        when Arel::Nodes::BoundSqlLiteral, Arel::Nodes::SqlLiteral
          raise ArgumentError, "cannot qualify literal SQL with a join alias"
        else
          NodeFreezer.copy_node(node) { |child| qualify_node(child, source, target) }
        end
      end

      def check_structural_compatibility!(other, method_name)
        incompatible = structurally_incompatible_values_for(other)
        return if incompatible.empty?

        raise ArgumentError, "Relation passed to ##{method_name} must be structurally compatible. Incompatible values: #{incompatible.inspect}"
      end

      def structurally_incompatible_values_for(other)
        incompatible = []

        STRUCTURAL_CLAUSES.each do |clause_name, reader|
          next unless @state.respond_to?(reader) && other.state.respond_to?(reader)
          # Different HAVING filters can combine only over the same input rows.
          next if clause_name == :having && !group_values.empty? && where_clause == other.where_clause

          if @state.public_send(reader) != other.state.public_send(reader)
            incompatible << clause_name
          end
        end

        incompatible
      end

      def freeze_where_clause(clause)
        return WhereClause.empty if clause.empty?
        return clause if clause.predicates.all? { |node| NodeFreezer.deeply_frozen?(node) }

        WhereClause.new(clause.predicates.map { |node| freeze_node(node) })
      end

      def extract_rewhere_conditions(args, kwargs)
        conditions = {}

        hashes = kwargs.empty? ? args : [*args, kwargs]
        hashes.each do |arg|
          unless arg.is_a?(Hash)
            raise ArgumentError, "rewhere requires a Hash condition, got #{arg.class}"
          end

          conditions.merge!(arg) do |key, previous, current|
            unless previous.is_a?(Hash) && current.is_a?(Hash) && resolve_predicate_target(key)
              raise ArgumentError, "Duplicate column #{key}"
            end

            previous.merge(current) { |column| raise ArgumentError, "Duplicate column #{column}" }
          end
        end

        if conditions.empty?
          raise ArgumentError, "rewhere requires at least one Hash condition"
        end

        conditions
      end

      def normalize_unscope_where_targets(target)
        targets = target.is_a?(Array) ? target : [target]
        if targets.empty?
          raise ArgumentError, "unscope(where: ...) requires at least one column"
        end

        targets.map { |item| validate_unscope_where_target(item) }
      end

      def validate_unscope_where_target(item)
        case item
        when Symbol, String
          str = item.to_s
          if str.empty?
            raise ArgumentError, "unscope(where: ...) column name cannot be empty"
          end

          str.include?(".") ? str : {@table.name => str}
        when Arel::Attributes::Attribute
          item
        when Hash
          if item.empty?
            raise ArgumentError, "unscope(where: ...) table column hash cannot be empty"
          end

          item.each do |table_key, col_names|
            unless valid_identifier?(table_key)
              raise ArgumentError, "invalid table name in unscope(where: ...): #{table_key.inspect}"
            end

            cols = col_names.is_a?(Array) ? col_names : [col_names]
            if cols.empty?
              raise ArgumentError, "unscope(where: ...) requires at least one column"
            end

            cols.each do |col|
              unless valid_identifier?(col)
                raise ArgumentError, "invalid column name in unscope(where: ...): #{col.inspect}"
              end
            end
          end
          item
        else
          raise ArgumentError, "unsupported unscope(where: ...) target: #{item.inspect}"
        end
      end

      def valid_identifier?(name)
        (name.is_a?(Symbol) || name.is_a?(String)) && !name.to_s.empty?
      end
    end
  end
end
