# frozen_string_literal: true

require "value_record/arel/bind_value"
require "value_record/arel/compiler"
require "value_record/arel/delete_manager"
require "value_record/arel/insert_manager"
require "value_record/arel/nodes"
require "value_record/arel/table"
require "value_record/arel/update_manager"

module ValueRecord
  module Arel
    class WriteCompiler
      def self.compile_insert(quoter: Quoter.new, **options)
        new(quoter: quoter).compile_insert(**options)
      end

      def self.compile_update(quoter: Quoter.new, **options)
        new(quoter: quoter).compile_update(**options)
      end

      def self.compile_delete(quoter: Quoter.new, **options)
        new(quoter: quoter).compile_delete(**options)
      end

      def initialize(quoter: Quoter.new)
        @compiler = Compiler.new(quoter: quoter)
      end

      def compile_insert(table:, values: {}, returning: nil, types: {})
        table = normalize_table(table)
        manager = InsertManager.new(table).insert(bound_fields(table, values, types))
        @compiler.compile(manager.returning(*returning))
      end

      def compile_update(table:, assignments:, where: nil, returning: nil, types: {})
        Nodes::UpdateStatement.validate_assignments!(assignments)
        table = normalize_table(table)
        manager = UpdateManager.new(table).set(bound_fields(table, assignments, types))
        manager.wheres = predicates(table, where, types)
        @compiler.compile(manager.returning(*returning))
      end

      def compile_delete(table:, where: nil, returning: nil, types: {})
        table = normalize_table(table)
        manager = DeleteManager.new(table)
        manager.wheres = predicates(table, where, types)
        @compiler.compile(manager.returning(*returning))
      end

      private

      def normalize_table(table)
        table.is_a?(Table) ? table : Table.new(table.to_s)
      end

      def predicates(table, where, types)
        if where.is_a?(Hash)
          return bound_fields(table, where, types).map { |column, bind| column.eq(bind) }
        end

        predicates = Array(where)
        raise ArgumentError, "Expected a hash or Arel predicates for where" unless predicates.all?(Nodes::Node)

        predicates
      end

      def bound_fields(table, fields, types)
        fields.map do |column, value|
          name = column.to_s
          bind = BindValue.wrap(value, name: name, type: types[name.to_sym])
          [table[name], Nodes::BindParam.new(bind)]
        end
      end
    end
  end
end
