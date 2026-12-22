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
      PLACEHOLDERS = Array.new(1024) { |i| "$#{i + 1}".freeze }.freeze
      EMPTY_BINDS = [].freeze
      EMPTY_TYPES = {}.freeze
      private_constant :PLACEHOLDERS, :EMPTY_BINDS, :EMPTY_TYPES

      def self.default
        @default ||= new(quoter: Quoter.default)
      end

      def self.compile_insert(quoter: Quoter.default, **options)
        return default.compile_insert(**options) if quoter.equal?(Quoter.default)

        new(quoter: quoter).compile_insert(**options)
      end

      def self.compile_update(quoter: Quoter.default, **options)
        return default.compile_update(**options) if quoter.equal?(Quoter.default)

        new(quoter: quoter).compile_update(**options)
      end

      def self.compile_delete(quoter: Quoter.default, **options)
        return default.compile_delete(**options) if quoter.equal?(Quoter.default)

        new(quoter: quoter).compile_delete(**options)
      end

      def initialize(quoter: Quoter.default)
        @quoter = quoter
        @compiler = quoter.equal?(Quoter.default) ? Compiler.default : Compiler.new(quoter: quoter)
      end

      def compile_insert(table:, values: EMPTY_TYPES, returning: nil, types: EMPTY_TYPES)
        if simple_table?(table)
          return compile_direct_insert(table, values, returning, types)
        end

        table = normalize_table(table)
        manager = InsertManager.new(table).insert(bound_fields(table, values, types))
        @compiler.compile(manager.returning(*normalize_returning(returning)))
      end

      def compile_update(table:, assignments:, where: nil, returning: nil, types: EMPTY_TYPES)
        Nodes::UpdateStatement.validate_assignments!(assignments)
        if simple_table?(table) && (where.nil? || where.is_a?(Hash)) && assignments.none? { |_, value| value.is_a?(Nodes::BoundSqlLiteral) }
          return compile_direct_update(table, assignments, where, returning, types)
        end

        table = normalize_table(table)
        manager = UpdateManager.new(table).set(bound_fields(table, assignments, types))
        manager.wheres = predicates(table, where, types)
        @compiler.compile(manager.returning(*normalize_returning(returning)))
      end

      def compile_delete(table:, where: nil, returning: nil, types: EMPTY_TYPES)
        if simple_table?(table) && (where.nil? || where.is_a?(Hash))
          return compile_direct_delete(table, where, returning, types)
        end

        table = normalize_table(table)
        manager = DeleteManager.new(table)
        manager.wheres = predicates(table, where, types)
        @compiler.compile(manager.returning(*normalize_returning(returning)))
      end

      private

      def simple_table?(table)
        !(table.is_a?(Table) && (table.name.is_a?(Nodes::Node) || table.table_alias))
      end

      def compile_direct_insert(table, values, returning, types)
        quoted_table = quote_table(table)
        if values.empty?
          sql = +"INSERT INTO " << quoted_table << " DEFAULT VALUES"
          append_returning(sql, returning)
          return CompiledQuery.new(sql: sql.freeze, binds: EMPTY_BINDS)
        end

        sql = +"INSERT INTO " << quoted_table << " ("
        binds = []
        values.each do |column, value|
          name = column.is_a?(Symbol) ? column.name : column.to_s
          sql << ", " unless binds.empty?
          sql << quote_column(name)
          binds << serialize_write_value(value, name, types)
        end
        sql << ") VALUES ("
        binds.length.times do |index|
          sql << ", " unless index == 0
          sql << placeholder(index)
        end
        sql << ")"
        append_returning(sql, returning)
        CompiledQuery.new(sql: sql.freeze, binds: binds)
      end

      def compile_direct_update(table, assignments, where, returning, types)
        quoted_table = quote_table(table)
        sql = +"UPDATE " << quoted_table << " SET "
        binds = []
        assignments.each do |column, value|
          name = column.is_a?(Symbol) ? column.name : column.to_s
          sql << ", " unless binds.empty?
          sql << quote_column(name) << " = " << placeholder(binds.length)
          binds << serialize_write_value(value, name, types)
        end
        append_hash_where(sql, quoted_table, where, types, binds) if where && !where.empty?
        append_returning(sql, returning)
        CompiledQuery.new(sql: sql.freeze, binds: binds)
      end

      def compile_direct_delete(table, where, returning, types)
        quoted_table = quote_table(table)
        sql = +"DELETE FROM " << quoted_table
        binds = nil
        if where && !where.empty?
          binds = []
          append_hash_where(sql, quoted_table, where, types, binds)
        end
        append_returning(sql, returning)
        CompiledQuery.new(sql: sql.freeze, binds: (binds && !binds.empty?) ? binds : EMPTY_BINDS)
      end

      def quote_table(table)
        name = if table.is_a?(Table)
          table.name
        elsif table.is_a?(Symbol)
          table.name
        else
          table.to_s
        end
        @quoter.quote_table_name(name)
      end

      def placeholder(index)
        PLACEHOLDERS[index] || "$#{index + 1}"
      end

      def serialize_write_value(value, name, types)
        type = types.empty? ? nil : types[name.to_sym]
        if value.is_a?(BindValue)
          if type.nil? || type.equal?(value.type)
            return value.value_for_database unless value.name.nil?
            return BindValue.serialize_value(value.type, value.value, name) if value.type.respond_to?(:serialize)

            value.value
          elsif type.respond_to?(:serialize)
            BindValue.serialize_value(type, value.value, value.name || name)
          else
            value.value
          end
        elsif type.respond_to?(:serialize)
          BindValue.serialize_value(type, value, name)
        else
          value
        end
      end

      def write_where_unboundable?(value, name, types)
        type = types.empty? ? nil : types[name.to_sym]
        if type
          raw = value.is_a?(BindValue) ? value.value : value
          return type.respond_to?(:unboundable?) && type.unboundable?(raw)
        end

        value.is_a?(BindValue) ? value.unboundable? : false
      end

      def append_hash_where(sql, quoted_table, where, types, binds)
        sql << " WHERE "
        first = true
        where.each do |column, value|
          sql << " AND " unless first
          first = false
          name = column.is_a?(Symbol) ? column.name : column.to_s
          if write_where_unboundable?(value, name, types)
            sql << "1=0"
          elsif value.nil? || (value.is_a?(BindValue) && value.nil?)
            sql << quoted_table << "." << quote_column(name) << " IS NULL"
          else
            sql << quoted_table << "." << quote_column(name) << " = " << placeholder(binds.length)
            binds << serialize_write_value(value, name, types)
          end
        end
      end

      def quote_column(name)
        quoted = @quoter.quote_column_name(name)
        (name == "*" && quoted == "*") ? '"*"' : quoted
      end

      def append_returning(sql, returning)
        return if returning.nil? || returning.equal?(false)

        if wildcard_returning?(returning)
          sql << " RETURNING *"
          return
        end

        if returning.is_a?(Array)
          return if returning.empty?

          sql << " RETURNING "
          returning.each_with_index do |column, index|
            sql << ", " unless index == 0
            sql << quote_returning_column(column)
          end
        else
          sql << " RETURNING " << quote_returning_column(returning)
        end
      end

      def wildcard_returning?(returning)
        returning == :* || returning == "*" || returning.equal?(true) ||
          (returning.is_a?(Nodes::SqlLiteral) && returning == "*")
      end

      def quote_returning_column(column)
        return column.to_s if column.is_a?(Nodes::SqlLiteral)

        name = column.is_a?(Attributes::Attribute) ? column.name : column
        return name.to_s if name.is_a?(Nodes::SqlLiteral)

        str = name.is_a?(Symbol) ? name.name : name.to_s
        quote_column(str)
      end

      def normalize_returning(returning)
        return [] if returning.nil? || returning.equal?(false)
        return [Nodes::SqlLiteral.new("*", retryable: true)] if wildcard_returning?(returning)

        columns = returning.is_a?(Array) ? returning : [returning]
        columns.map do |column|
          if column.is_a?(Nodes::SqlLiteral)
            column
          elsif column.is_a?(Attributes::Attribute) && column.name.is_a?(Nodes::SqlLiteral)
            column.name
          else
            name = column.is_a?(Attributes::Attribute) ? column.name : column
            str = name.is_a?(Symbol) ? name.name : name.to_s
            (str == "*") ? Nodes::UnqualifiedColumn.new(:*) : column
          end
        end
      end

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
          name = column.is_a?(Symbol) ? column.name : column.to_s
          next [table[name], value] if value.is_a?(Nodes::BoundSqlLiteral)

          bind = BindValue.wrap(value, name: name, type: types[name.to_sym])
          [table[name], Nodes::BindParam.new(bind)]
        end
      end
    end
  end
end
