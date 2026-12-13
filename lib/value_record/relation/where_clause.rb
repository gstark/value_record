# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/where_clause.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Relation, enforced strict frozen immutability, removed ActiveSupport dependencies, handled empty-clause inversion/AST, and extended attribute extraction and predicate inversion for ValueRecord::Arel nodes.

require "value_record/arel"

module ValueRecord
  class Relation
    class WhereClause
      attr_reader :predicates

      def self.empty
        @empty ||= new([])
      end

      def self.from_trusted(frozen_predicates)
        return empty if frozen_predicates.empty?

        instance = allocate
        instance.send(:initialize_trusted, frozen_predicates)
        instance
      end

      def initialize(predicates = [])
        require "value_record/relation" unless defined?(NodeFreezer)
        initialize_trusted(NodeFreezer.freeze_node(Array(predicates)))
      end

      def empty?
        predicates.empty?
      end

      def any?
        predicates.any?
      end

      def to_a
        predicates
      end

      def +(other)
        return other if predicates.empty?
        return self if other.predicates.empty?

        WhereClause.from_trusted((predicates + other.predicates).freeze)
      end

      def -(other)
        WhereClause.new(predicates - other.predicates)
      end

      def |(other)
        WhereClause.new(predicates | other.predicates)
      end

      def merge(other)
        kept = except_predicates(other.extract_attributes)

        WhereClause.new(kept | other.predicates)
      end

      def except(*columns)
        WhereClause.new(except_predicates(columns))
      end

      def or(other)
        left = self - other
        common = self - left
        right = other - common

        if left.empty? || right.empty?
          return common
        end

        left_ast = left.ast
        right_ast = right.ast
        return common if left_ast.nil? || right_ast.nil?

        left_ast = left_ast.expr if left_ast.is_a?(Arel::Nodes::Grouping)
        right_ast = right_ast.expr if right_ast.is_a?(Arel::Nodes::Grouping)

        or_clause = if left_ast.is_a?(Arel::Nodes::Or)
          Arel::Nodes::Or.new(left_ast.children + [right_ast])
        else
          Arel::Nodes::Or.new([left_ast, right_ast])
        end

        WhereClause.new(common.predicates + [Arel::Nodes::Grouping.new(or_clause)])
      end

      def invert
        nodes = non_empty_predicates
        return WhereClause.empty if nodes.empty?

        inverted_predicates = if nodes.size == 1
          [invert_predicate(nodes.first)]
        else
          [Arel::Nodes::Not.new(ast)]
        end

        WhereClause.new(inverted_predicates)
      end

      def ast
        nodes = non_empty_predicates
        return nil if nodes.empty?
        return normalize_sql_node(nodes.first) if nodes.one?

        Arel::Nodes::And.new(wrap_sql_literals(nodes))
      end

      def to_h(table_name = nil, equality_only: false)
        expected_table = table_name&.to_s

        equalities(predicates, equality_only).each_with_object({}) do |node, hash|
          next unless node.left.is_a?(Arel::Attributes::Attribute)
          next if expected_table && node.left.relation.name.to_s != expected_table

          hash[node.left.name.to_s] = extract_node_value(node.right)
        end
      end

      def contradiction?
        predicates.any? do |node|
          case node
          when Arel::Nodes::False
            true
          when Arel::Nodes::In
            node.right.is_a?(Array) && node.right.empty?
          when Arel::Nodes::Equality
            node.right.respond_to?(:unboundable?) && node.right.unboundable?
          else
            false
          end
        end
      end

      def ==(other)
        other.is_a?(WhereClause) && predicates == other.predicates
      end
      alias_method :eql?, :==

      def hash
        [self.class, predicates].hash
      end

      def extract_attributes
        attrs = []
        each_attributes { |attr, _| attrs << attr }
        attrs
      end

      private

      ARRAY_WITH_EMPTY_STRING = [""].freeze
      private_constant :ARRAY_WITH_EMPTY_STRING

      def non_empty_predicates
        return predicates unless predicates.include?("")

        predicates - ARRAY_WITH_EMPTY_STRING
      end

      def normalize_sql_node(node)
        case node
        when Arel::Nodes::SqlLiteral
          node
        when ::String
          Arel::Nodes::SqlLiteral.new(node)
        else
          node
        end
      end

      def wrap_sql_literals(nodes)
        return nodes unless nodes.any? { |node| node.is_a?(::String) }

        nodes.map do |node|
          case node
          when Arel::Nodes::SqlLiteral
            Arel::Nodes::Grouping.new(node)
          when ::String
            Arel::Nodes::Grouping.new(Arel::Nodes::SqlLiteral.new(node))
          else
            node
          end
        end
      end

      def invert_predicate(node)
        case node
        when NilClass
          raise ArgumentError, "Invalid argument for .where.not(), got nil."
        when Arel::Nodes::SqlLiteral
          Arel::Nodes::Not.new(Arel::Nodes::Grouping.new(node))
        when ::String
          Arel::Nodes::Not.new(Arel::Nodes::Grouping.new(Arel::Nodes::SqlLiteral.new(node)))
        when Arel::Nodes::Not
          unwrap_not(node)
        else
          node.respond_to?(:invert) ? node.invert : Arel::Nodes::Not.new(node)
        end
      end

      def unwrap_not(node)
        expr = node.expr
        case expr
        when Arel::Nodes::Or, Arel::Nodes::SqlLiteral
          Arel::Nodes::Grouping.new(expr)
        else
          expr
        end
      end

      def each_attributes
        predicates.each do |node|
          attr = extract_attribute(node) || begin
            node.left if equality_node?(node) && node.left.is_a?(Arel::Predications)
          end

          yield attr, node if attr
        end
      end

      def extract_attribute(node)
        attr_node = nil

        valid_attrs = fetch_node_attributes(node) do |attr|
          !attr_node || attr_node == attr
        ensure
          attr_node = attr
        end
        return unless valid_attrs

        attr_node
      end

      def fetch_node_attributes(node, &block)
        return if node.is_a?(::String)

        case node
        when Arel::Nodes::Not, Arel::Nodes::Grouping
          fetch_node_attributes(node.expr, &block)
        when Arel::Nodes::Nary
          node.children.any? && node.children.all? { |child| fetch_node_attributes(child, &block) }
        when Arel::Nodes::Matches
          if node.left.is_a?(Arel::Attributes::Attribute)
            yield node.left
          elsif node.right.is_a?(Arel::Attributes::Attribute)
            yield node.right
          end
        else
          node.fetch_attribute(&block) if node.respond_to?(:fetch_attribute)
        end
      end

      def equality_node?(node)
        !node.is_a?(::String) && node.respond_to?(:equality?) && node.equality?
      end

      def equalities(nodes, equality_only)
        matched = []

        nodes.each do |node|
          if equality_only ? node.is_a?(Arel::Nodes::Equality) : equality_node?(node)
            matched << node
          elsif node.is_a?(Arel::Nodes::And)
            matched.concat(equalities(node.children, equality_only))
          end
        end

        matched
      end

      def extract_node_value(node)
        if node.respond_to?(:value_before_type_cast)
          node.value_before_type_cast
        elsif node.is_a?(Array)
          node.map { |value| extract_node_value(value) }
        end
      end

      def except_predicates(columns)
        return predicates if columns.empty?

        attrs = []
        non_attrs = []
        column_names = []
        qualified_columns = []

        columns.each do |column|
          case column
          when Arel::Attributes::Attribute
            attrs << column
          when Arel::Predications
            non_attrs << column
          when Hash
            column.each do |table, names|
              table_name = table.to_s
              Array(names).each { |name| qualified_columns << [table_name, name.to_s] }
            end
          else
            name = column.to_s
            if name.include?(".")
              table_name, _, col_name = name.rpartition(".")
              qualified_columns << [table_name, col_name]
            else
              column_names << name
            end
          end
        end

        predicates.reject do |node|
          if !non_attrs.empty? && equality_node?(node) && node.left.is_a?(Arel::Predications)
            next true if non_attrs.include?(node.left)
          end

          fetch_node_attributes(node) do |attr|
            attrs.include?(attr) ||
              column_names.include?(attr.name.to_s) ||
              matches_qualified_column?(attr, qualified_columns)
          end
        end
      end

      def initialize_trusted(frozen_predicates)
        @predicates = frozen_predicates
        freeze
      end

      def matches_qualified_column?(attr, qualified_columns)
        return false if qualified_columns.empty?

        attr_name = attr.name.to_s
        relation = attr.relation
        relation_names = []
        relation_names << relation.name.to_s if relation.respond_to?(:name) && relation.name
        relation_names << relation.table_alias.to_s if relation.respond_to?(:table_alias) && relation.table_alias

        qualified_columns.any? do |table_name, col_name|
          col_name == attr_name && relation_names.include?(table_name)
        end
      end
    end
  end
end
