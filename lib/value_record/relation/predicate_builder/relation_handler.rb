# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/relation_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Build a single-column ValueRecord subquery using the subquery relation's own table and executor metadata.

module ValueRecord
  class Relation
    class PredicateBuilder
      class RelationHandler
        def call(attribute, relation)
          raise ArgumentError, "locked relations cannot be used as subqueries" if relation.lock_value

          manager = Executor.build_select_manager(relation)
          manager.projections = [projection(relation)]
          attribute.in(manager)
        end

        private

        def projection(relation)
          columns = if relation.respond_to?(:select_values)
            relation.select_values
          elsif relation.state.respond_to?(:select_values)
            relation.state.select_values
          end
          return primary_key(relation) if columns.nil? || columns.empty?
          raise ArgumentError, "Subquery must select one column" unless columns.size == 1

          column = columns.first
          if column.is_a?(Arel::Attributes::Attribute) && column.relation == relation.table
            column = column.name
          end
          unless column.is_a?(String) || column.is_a?(Symbol)
            raise ArgumentError, "Expected a column of #{relation.table.name}"
          end
          return primary_key(relation) if column.to_s == "*"

          metadata = table_metadata(relation)
          if metadata && !metadata.column(column)
            raise UnknownColumnError, "Unknown column #{column.inspect} on #{relation.table.name}"
          end
          relation.table[column.to_s]
        end

        def primary_key(relation)
          metadata = table_metadata(relation)
          key = if metadata
            metadata.primary_key
          elsif relation.model.respond_to?(:primary_key)
            relation.model.primary_key
          end
          unless key.is_a?(String) || key.is_a?(Symbol)
            raise ArgumentError, "Subquery on #{relation.table.name} requires a single primary key or an explicit column"
          end

          relation.table[key]
        end

        # Prefer the subquery's own executor/table metadata so per-relation tables
        # and executors do not depend on class-level adapter or table_name state.
        def table_metadata(relation)
          executor = relation_executor(relation)
          if executor.respond_to?(:schema_cache) && (cache = executor.schema_cache)
            pk_override = executor.respond_to?(:primary_key) ? executor.primary_key : nil
            return cache.fetch(relation.table.name, primary_key: pk_override)
          end

          model = relation.model
          if model.respond_to?(:schema_cache) && (cache = model.schema_cache)
            if model.respond_to?(:table_metadata) && same_table_as_model?(model, relation.table)
              return model.table_metadata
            end

            return cache.fetch(relation.table.name)
          end

          if model.respond_to?(:table_metadata) && !model.respond_to?(:schema_cache) &&
              (!model.respond_to?(:table_name) || same_table_as_model?(model, relation.table))
            return model.table_metadata
          end

          nil
        end

        def relation_executor(relation)
          if relation.respond_to?(:executor)
            relation.executor
          elsif relation.instance_variable_defined?(:@executor)
            relation.instance_variable_get(:@executor)
          end
        end

        def same_table_as_model?(model, table)
          return false unless model.respond_to?(:table_name)

          model.table_name.to_s == table.name.to_s
        rescue ConfigurationError
          false
        end
      end
    end
  end
end
