# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/tree_manager.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, removed to_dot and implicit Table.engine fallback, and required an explicit visitor in #to_sql.

require "value_record/arel/factory_methods"

module ValueRecord
  module Arel
    class TreeManager
      include FactoryMethods

      attr_reader :ast

      def to_sql(visitor = nil)
        unless visitor.respond_to?(:accept)
          raise ArgumentError, "A visitor responding to #accept is required to compile SQL"
        end

        collector = Collectors::SQLString.new
        visitor.accept(@ast, collector).value
      end

      def initialize_copy(other)
        super
        @ast = @ast.clone
      end
    end
  end
end
