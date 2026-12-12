# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/insert_manager.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, added RETURNING, and kept empty inserts chainable.

require "value_record/arel/nodes/insert_statement"
require "value_record/arel/nodes/values_list"
require "value_record/arel/tree_manager"

module ValueRecord
  module Arel
    class InsertManager < TreeManager
      def initialize(table = nil)
        @ast = Nodes::InsertStatement.new(table)
      end

      def into(table)
        @ast.relation = table
        self
      end

      def columns
        @ast.columns
      end

      def values=(values)
        @ast.values = values
      end

      def insert(fields)
        return self if fields.empty?

        @ast.relation ||= fields.first.first.relation
        @ast.columns, values = fields.to_a.transpose
        @ast.values = create_values_list([values])
        self
      end

      def create_values_list(rows)
        Nodes::ValuesList.new(rows)
      end

      def returning(*columns)
        @ast.returning = columns
        self
      end
    end
  end
end
