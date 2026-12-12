# frozen_string_literal: true

require "value_record/arel/write_compiler"

module ValueRecord
  class Relation
    module BulkMutations
      # Without a WHERE predicate, both methods require allow_unfiltered: true.
      # A positional Hash contains only assignments, including any column
      # named allow_unfiltered. Only the keyword option permits a full-table write.
      #
      # Bulk writes have no snapshot to check. update_all neither increments the
      # version nor touches timestamps automatically. With optimistic locking
      # enabled, the configured locking column cannot be assigned explicitly.
      def update_all(attributes = UNSPECIFIED, allow_unfiltered: false, **kwargs)
        where = bulk_predicate(allow_unfiltered)
        attributes = normalize_bulk_assignments(attributes, kwargs)
        assignments = bind_bulk_assignments(attributes)
        return 0 if null_relation?

        compiled = Arel::WriteCompiler.compile_update(table:, assignments:, where:)
        execute_bulk_write(compiled, :update)
      end

      def delete_all(allow_unfiltered: false)
        where = bulk_predicate(allow_unfiltered)
        return 0 if null_relation?

        compiled = Arel::WriteCompiler.compile_delete(table:, where:)
        execute_bulk_write(compiled, :delete)
      end

      private

      def bulk_schema_cached?
        @executor.is_a?(Executor) && @executor.schema_cache.respond_to?(:cached?) &&
          @executor.schema_cache.cached?(table.name, primary_key: @executor.primary_key)
      end

      def bind_bulk_assignments(attributes)
        # Validate against cached columns on none without issuing a schema query.
        return if null_relation? && !bulk_schema_cached?

        metadata = @executor.schema_cache.fetch(table.name, primary_key: @executor.primary_key)
        attributes.to_h do |name, value|
          column = metadata.column(name)
          raise ArgumentError, "Unknown column #{name.inspect} on #{table.name}" unless column
          raise ArgumentError, "Cannot update generated column #{name.inspect}" if column.generated?
          if column.identity == :always
            raise ArgumentError, "Cannot update GENERATED ALWAYS AS IDENTITY column #{name.inspect}"
          end

          codec = @executor.type_registry.for_column(column)
          cast = codec.cast(value, field: name)
          [name, Arel::BindValue.new(name: name.to_s, value: cast, type: codec)]
        end
      end

      def normalize_bulk_assignments(attributes, kwargs)
        if attributes.equal?(UNSPECIFIED)
          attributes = kwargs
        elsif !kwargs.empty?
          raise ArgumentError, "Cannot pass both positional attributes and keyword arguments"
        end
        raise ArgumentError, "Expected a Hash of assignments" unless attributes.is_a?(Hash)
        raise ArgumentError, "update_all requires at least one assignment" if attributes.empty?

        normalized = {}
        attributes.each do |key, value|
          name = validate_column_name(key).to_sym
          raise ArgumentError, "Duplicate assignment for #{name.inspect}" if normalized.key?(name)

          normalized[name] = value
        end
        locking_column = model.locking_column if model.respond_to?(:locking_column)
        if locking_column && normalized.key?(locking_column)
          raise ArgumentError, "Cannot change locking column #{locking_column.inspect} on #{model_label}"
        end
        normalized
      end

      def execute_bulk_write(compiled, category)
        @executor.adapter.execute(compiled.sql, compiled.binds, category:).affected_rows
      rescue ConstraintViolation => error
        # The driver exception can contain the failing row and bind values.
        safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
        raise safe, cause: nil
      end

      def bulk_predicate(allow_unfiltered)
        unsupported = []
        unsupported << :joins unless joins_values.empty?
        unsupported << :limit unless limit_value.nil?
        unsupported << :offset unless offset_value.nil?
        unsupported << :order unless order_values.empty?
        unsupported << :distinct if distinct_value == true
        unsupported << :select unless select_values.empty?
        unsupported << :group if respond_to?(:group_values) && !group_values.empty?
        unsupported << :having if respond_to?(:having_clause) && !having_clause.empty?
        unless unsupported.empty?
          raise ArgumentError, "Bulk writes do not support #{unsupported.join(", ")}"
        end
        return if null_relation?

        predicate = where_clause.ast unless where_clause.empty?
        if (!predicate || tautology_predicate?(predicate)) && !allow_unfiltered.equal?(true)
          raise ArgumentError, "Unfiltered bulk writes require allow_unfiltered: true"
        end
        unless @executor.is_a?(Executor)
          raise ConfigurationError, "Bulk writes require a query executor with an adapter for #{model_label}"
        end
        predicate
      end

      def tautology_predicate?(node)
        case node
        when Arel::Nodes::True
          true
        when Arel::Nodes::Grouping
          tautology_predicate?(node.expr)
        when Arel::Nodes::Not
          contradiction_predicate?(node.expr)
        when Arel::Nodes::NotIn
          node.right.is_a?(Array) && (node.right.empty? || node.right.all? { |v| bulk_unboundable?(v) })
        when Arel::Nodes::NotEqual
          bulk_unboundable?(node.right)
        when Arel::Nodes::GreaterThan, Arel::Nodes::GreaterThanOrEqual
          bulk_unboundable?(node.right) == -1
        when Arel::Nodes::LessThan, Arel::Nodes::LessThanOrEqual
          bulk_unboundable?(node.right) == 1
        when Arel::Nodes::And
          !node.children.empty? && node.children.all? { |child| tautology_predicate?(child) }
        when Arel::Nodes::Or
          node.children.any? { |child| tautology_predicate?(child) }
        else
          false
        end
      end

      def contradiction_predicate?(node)
        case node
        when Arel::Nodes::False
          true
        when Arel::Nodes::Grouping
          contradiction_predicate?(node.expr)
        when Arel::Nodes::Not
          tautology_predicate?(node.expr)
        when Arel::Nodes::In
          node.right.is_a?(Array) && (node.right.empty? || node.right.all? { |v| bulk_unboundable?(v) })
        when Arel::Nodes::Equality
          bulk_unboundable?(node.right)
        when Arel::Nodes::And
          node.children.any? { |child| contradiction_predicate?(child) }
        when Arel::Nodes::Or
          !node.children.empty? && node.children.all? { |child| contradiction_predicate?(child) }
        else
          false
        end
      end

      def bulk_unboundable?(value)
        value.respond_to?(:unboundable?) && value.unboundable?
      end
    end
  end
end
