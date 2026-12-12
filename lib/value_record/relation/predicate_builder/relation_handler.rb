# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/relation_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Build a single-column ValueRecord subquery with the relation executor.

module ValueRecord
  class Relation
    class PredicateBuilder
      class RelationHandler
        def call(attribute, relation)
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

          if relation.model.respond_to?(:table_metadata) && !relation.model.table_metadata.column(column)
            raise UnknownColumnError, "Unknown column #{column.inspect} on #{relation.table.name}"
          end
          relation.table[column.to_s]
        end

        def primary_key(relation)
          model = relation.model
          key = if model.respond_to?(:table_metadata)
            model.table_metadata.primary_key
          elsif model.respond_to?(:primary_key)
            model.primary_key
          end
          unless key.is_a?(String) || key.is_a?(Symbol)
            raise ArgumentError, "Subquery on #{relation.table.name} requires a single primary key or an explicit column"
          end

          relation.table[key]
        end
      end
    end
  end
end
