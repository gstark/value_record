# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/update_manager.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and kept predicate and RETURNING support.

require "value_record/arel/nodes/binary"
require "value_record/arel/nodes/unqualified_column"
require "value_record/arel/nodes/update_statement"
require "value_record/arel/tree_manager"

module ValueRecord
  module Arel
    class UpdateManager < TreeManager
      def initialize(table = nil)
        @ast = Nodes::UpdateStatement.new(table)
      end

      def table(table)
        @ast.relation = table
        self
      end

      def set(values)
        @ast.values = values.map do |column, value|
          Nodes::Assignment.new(Nodes::UnqualifiedColumn.new(column), value)
        end
        self
      end

      def where(expr)
        @ast.wheres << expr
        self
      end

      def wheres=(wheres)
        @ast.wheres = wheres
      end

      def returning(*columns)
        @ast.returning = columns
        self
      end
    end
  end
end
