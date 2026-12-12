# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/join_builder"
require "value_record/errors"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  class Relation
    class Executor
      EMPTY_RESULT = [].freeze
      EMPTY_SQL = ""
      NULL_PREDICATE = Arel::Nodes::In.new(Arel::Nodes::SqlLiteral.new("1").freeze, [].freeze).freeze
      private_constant :EMPTY_RESULT, :EMPTY_SQL, :NULL_PREDICATE

      attr_reader :model, :adapter, :schema_cache, :type_registry, :primary_key

      def self.build_select_manager(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end

        table = relation.table
        manager = Arel::SelectManager.new(table)
        projections = relation.select_values.empty? ? [table[Arel.star]] : relation.select_values
        manager.project(*projections)
        Associations::JoinBuilder.apply(manager, table, relation.joins_values)
        manager.distinct(true) if relation.distinct_value == true
        if relation.null_relation?
          manager.where(NULL_PREDICATE)
        elsif !relation.where_clause.empty?
          manager.where(relation.where_clause.ast)
        end
        manager.group(*relation.group_values) unless relation.group_values.empty?
        manager.having(relation.having_clause.ast) unless relation.having_clause.empty?
        manager.order(*relation.order_values) unless relation.order_values.empty?
        manager.take(relation.limit_value) unless relation.limit_value.nil?
        manager.skip(relation.offset_value) unless relation.offset_value.nil?
        manager
      end

      def self.compile(relation, quoter: Arel::Quoter.new)
        Arel::Compiler.compile(build_select_manager(relation), quoter: quoter)
      end

      def self.to_sql(relation, quoter: Arel::Quoter.new)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_SQL if relation.null_relation?

        compile(relation, quoter: quoter).sql
      end

      def initialize(model:, adapter:, schema_cache: nil, type_registry: Types.default_registry, primary_key: nil, quoter: Arel::Quoter.new)
        unless adapter.respond_to?(:execute)
          raise ArgumentError, "adapter must respond to #execute"
        end

        resolved_cache = schema_cache.nil? ? Schema::Cache.for_adapter(adapter) : schema_cache
        unless resolved_cache.respond_to?(:fetch)
          raise ArgumentError, "schema_cache must respond to #fetch"
        end
        unless type_registry.respond_to?(:for_column) && type_registry.respond_to?(:resolve!)
          raise ArgumentError, "type_registry must respond to #for_column and #resolve!"
        end

        @model = model
        @adapter = adapter
        @schema_cache = resolved_cache
        @type_registry = type_registry
        @primary_key = primary_key
        @compiler = Arel::Compiler.new(quoter: quoter)
        freeze
      end

      def compile(relation)
        @compiler.compile(self.class.build_select_manager(relation))
      end

      def compile_manager(manager)
        @compiler.compile(manager)
      end

      def to_sql(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_SQL if relation.null_relation?

        compile(relation).sql
      end

      def call(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_RESULT if relation.null_relation?

        compiled = compile(relation)
        metadata = @schema_cache.fetch(relation.table.name, primary_key: @primary_key)
        result = @adapter.execute(compiled.sql, compiled.binds, category: :select)
        mode = relation.select_values.empty? ? :record : :auto
        RowMapper.new(
          model: relation.model || @model,
          table_metadata: metadata,
          registry: @type_registry,
          mode: mode
        ).map(result)
      end
    end
  end
end
