# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/delete_manager.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and kept predicate and RETURNING support.

require "value_record/arel/nodes/delete_statement"
require "value_record/arel/tree_manager"

module ValueRecord
  module Arel
    class DeleteManager < TreeManager
      def initialize(table = nil)
        @ast = Nodes::DeleteStatement.new(table)
      end

      def from(table)
        @ast.relation = table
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
