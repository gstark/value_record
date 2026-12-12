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
        order: :order_values,
        limit: :limit_value,
        offset: :offset_value,
        distinct: :distinct_value
      }.freeze
      STRUCTURAL_CLAUSES = {
        limit: :limit_value,
        order: :order_values,
        select: :select_values,
        offset: :offset_value,
        distinct: :distinct?,
        joins: :joins_values,
        group: :group_values
      }.freeze
      private_constant :SUPPORTED_CLAUSES, :STRUCTURAL_CLAUSES

      def none
        return self if null_relation?

        with_state(@state.with(null_relation: true))
      end

      def or(other)
        validate_combinable_relation!(other, :or)
        check_structural_compatibility!(other, :or)

        if null_relation? && other.null_relation?
          combined_where = freeze_where_clause(@state.where_clause.or(other.where_clause))
          return with_state(@state.with(where_clause: combined_where, null_relation: true))
        end
        return with_state(other.state) if null_relation?
        return self if other.null_relation?

        combined_where = freeze_where_clause(@state.where_clause.or(other.where_clause))
        with_state(@state.with(where_clause: combined_where))
      end

      def and(other)
        validate_combinable_relation!(other, :and)
        check_structural_compatibility!(other, :and)

        combined_where = freeze_where_clause(@state.where_clause + other.where_clause)
        with_state(
          @state.with(
            where_clause: combined_where,
            null_relation: null_relation? || other.null_relation?
          )
        )
      end

      def merge(other)
        validate_combinable_relation!(other, :merge)

        merged_where = freeze_where_clause(@state.where_clause.merge(other.where_clause))
        merged_selects = other.select_values.empty? ? @state.select_values : (@state.select_values + other.select_values).uniq
        merged_orders = other.order_values.empty? ? @state.order_values : (@state.order_values + other.order_values)

        with_state(
          @state.with(
            where_clause: merged_where,
            select_values: merged_selects,
            joins_values: join_builder.combine(joins_values, other.joins_values),
            order_values: merged_orders,
            limit_value: other.limit_value || limit_value,
            offset_value: other.offset_value || offset_value,
            distinct_value: other.distinct_value.nil? ? distinct_value : other.distinct_value,
            null_relation: null_relation? || other.null_relation?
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

      def validate_combinable_relation!(other, method_name)
        unless other.is_a?(Relation)
          raise ArgumentError, "You have passed #{other.class} object to ##{method_name}. Pass a ValueRecord::Relation object instead."
        end

        unless @model == other.model && @table == other.table
          raise ArgumentError, "Relation passed to ##{method_name} must be for the same model and table"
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

          if @state.public_send(reader) != other.state.public_send(reader)
            incompatible << clause_name
          end
        end

        incompatible
      end

      def freeze_where_clause(clause)
        return WhereClause.empty if clause.empty?
        return clause if clause.predicates.all?(&:frozen?)

        WhereClause.new(clause.predicates.map { |node| freeze_node(node) })
      end

      def extract_rewhere_conditions(args, kwargs)
        conditions = {}

        args.each do |arg|
          unless arg.is_a?(Hash)
            raise ArgumentError, "rewhere requires a Hash condition, got #{arg.class}"
          end

          arg.each do |key, value|
            conditions[key] = value
          end
        end

        kwargs.each do |key, value|
          conditions[key] = value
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
          if item.to_s.empty?
            raise ArgumentError, "unscope(where: ...) column name cannot be empty"
          end

          item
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
