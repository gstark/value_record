# frozen_string_literal: true

require "value_record/arel"
require "value_record/relation/where_clause"

module ValueRecord
  class Relation
    module QueryCombinators
      SUPPORTED_CLAUSES = %i[where order limit].freeze
      STRUCTURAL_CLAUSES = {
        limit: :limit_value,
        order: :order_values,
        select: :select_values,
        offset: :offset_value,
        distinct: :distinct_value,
        joins: :joins_values,
        group: :group_values
      }.freeze
      EMPTY_ARRAY = [].freeze
      private_constant :SUPPORTED_CLAUSES, :STRUCTURAL_CLAUSES, :EMPTY_ARRAY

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
        merged_orders = other.order_values.empty? ? @state.order_values : (@state.order_values + other.order_values)
        merged_limit = other.limit_value.nil? ? @state.limit_value : other.limit_value
        merged_null = null_relation? || other.null_relation?

        with_state(
          @state.with(
            where_clause: merged_where,
            order_values: merged_orders,
            limit_value: merged_limit,
            null_relation: merged_null
          )
        )
      end

      def rewhere(*args, **kwargs)
        conditions = extract_rewhere_conditions(args, kwargs)
        new_predicates = build_hash_predicates(conditions)
        new_clause = WhereClause.new(new_predicates)
        columns = conditions.keys.map { |column| @table[validate_column_name(column)] }
        replaced_clause = @state.where_clause.except(*columns) + new_clause

        with_state(@state.with(where_clause: replaced_clause))
      end

      def unscope(*clauses)
        if clauses.empty?
          raise ArgumentError, "unscope requires at least one clause"
        end

        where_clause = @state.where_clause
        order_values = @state.order_values
        limit_value = @state.limit_value

        clauses.each do |clause|
          case clause
          when Symbol
            case clause
            when :where
              where_clause = WhereClause.empty
            when :order
              order_values = EMPTY_ARRAY
            when :limit
              limit_value = nil
            else
              raise ArgumentError, "unsupported unscope clause: #{clause.inspect} (expected :where, :order, or :limit)"
            end
          when Hash
            if clause.empty?
              raise ArgumentError, "unscope hash cannot be empty"
            end

            clause.each do |key, target|
              unless key == :where
                raise ArgumentError, "column-level unscope is only supported for :where, got #{key.inspect}"
              end

              columns = normalize_unscope_where_targets(target)
              where_clause = where_clause.except(*columns)
            end
          else
            raise ArgumentError, "unsupported unscope clause: #{clause.inspect} (expected :where, :order, :limit, or {where: ...})"
          end
        end

        with_state(
          @state.with(
            where_clause: where_clause,
            order_values: order_values,
            limit_value: limit_value
          )
        )
      end

      def except(*clauses)
        return self if clauses.empty?

        where_clause = @state.where_clause
        order_values = @state.order_values
        limit_value = @state.limit_value

        clauses.each do |clause|
          unless clause.is_a?(Symbol) && SUPPORTED_CLAUSES.include?(clause)
            raise ArgumentError, "unsupported except clause: #{clause.inspect} (expected :where, :order, or :limit)"
          end

          case clause
          when :where
            where_clause = WhereClause.empty
          when :order
            order_values = EMPTY_ARRAY
          when :limit
            limit_value = nil
          end
        end

        with_state(
          @state.with(
            where_clause: where_clause,
            order_values: order_values,
            limit_value: limit_value
          )
        )
      end

      private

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
