# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/join_builder"
require "value_record/errors"
require "value_record/record"
require "value_record/relation/calculations"
require "value_record/relation/executor"
require "value_record/relation/finder_methods"
require "value_record/relation/predicate_builder"
require "value_record/relation/query_combinators"
require "value_record/relation/where_clause"
require "value_record/value_freezer"

module ValueRecord
  class Relation
    SAFE_IDENTIFIER = /\A[[:alpha:]_][[:alnum:]_$]*\z/
    private_constant :SAFE_IDENTIFIER

    module LockClause
      IDENTIFIER = "[[:alpha:]_][[:alnum:]_$]*"
      GRAMMAR = /\AFOR\s+(?:UPDATE|NO\s+KEY\s+UPDATE|SHARE|KEY\s+SHARE)(?:\s+OF\s+#{IDENTIFIER}(?:\s*,\s*#{IDENTIFIER})*)?(?:\s+(?:NOWAIT|SKIP\s+LOCKED))?\z/i
      private_constant :IDENTIFIER, :GRAMMAR

      def self.normalize(value)
        return nil if value.nil? || value.equal?(false)
        return "FOR UPDATE" if value.equal?(true)
        unless value.instance_of?(String) && GRAMMAR.match?(value)
          raise ArgumentError, "invalid lock clause"
        end

        value.dup.freeze
      end
    end
    private_constant :LockClause

    module EagerLoadSpec
      extend AssociationLookup

      EMPTY_SPECS = [].freeze
      private_constant :EMPTY_SPECS

      module_function

      def build(existing, associations, model)
        tree = {}
        merge_canonical_specs!(tree, existing)
        associations.each { |spec| walk_spec(spec, model, tree) }
        serialize_tree(tree)
      end

      def combine(left, right)
        return right if left.empty?
        return left if right.empty?

        tree = {}
        merge_canonical_specs!(tree, left)
        merge_canonical_specs!(tree, right)
        serialize_tree(tree)
      end

      def normalize_state_values(values, label)
        raise ArgumentError, "#{label} must be an Array of association specifications" unless values.is_a?(Array)
        return EMPTY_SPECS if values.empty?

        values.map { |entry| normalize_state_entry(entry, label) }.freeze
      end

      def find_target(specs, model, target_name)
        return nil if specs.empty? || !model.respond_to?(:reflect_on_association)

        find_target_in_specs(specs, model, target_name, EMPTY_SPECS)
      end

      def format_path(path)
        return path.first.inspect if path.one?

        "#{path.first}: #{format_nested(path[1..])}"
      end

      def format_nested(path)
        return path.first.inspect if path.one?

        "{#{format_path(path)}}"
      end

      def walk_spec(spec, model, tree)
        case spec
        when Symbol, String
          reflection = reflection_for(model, spec)
          tree[reflection.name] ||= {}
        when Array
          raise ArgumentError, "association specification cannot be an empty Array" if spec.empty?

          spec.each { |entry| walk_spec(entry, model, tree) }
        when Hash
          raise ArgumentError, "association specification cannot be an empty Hash" if spec.empty?

          seen = {}
          spec.each do |key, nested|
            reflection = reflection_for(model, key)
            if seen.key?(reflection.name)
              raise Associations::InvalidAssociationError, "duplicate association: #{reflection.name.inspect}"
            end

            seen[reflection.name] = true
            branch = (tree[reflection.name] ||= {})
            walk_spec(nested, reflection.target_class, branch)
          end
        else
          raise ArgumentError, "expected an association name, Array, or Hash, got #{spec.inspect}"
        end
      end

      def association_name?(name)
        (name.is_a?(Symbol) || name.instance_of?(String)) && SAFE_IDENTIFIER.match?(name)
      end

      def merge_canonical_specs!(tree, specs)
        specs.each { |entry| merge_canonical_entry!(tree, entry) }
      end

      def merge_canonical_entry!(tree, entry)
        case entry
        when Symbol
          tree[entry] ||= {}
        when Array
          entry.each { |item| merge_canonical_entry!(tree, item) }
        when Hash
          entry.each do |key, nested|
            branch = (tree[key] ||= {})
            merge_canonical_entry!(branch, nested)
          end
        end
      end

      def serialize_tree(tree)
        tree.map do |name, children|
          children.empty? ? name : {name => serialize_children(children)}.freeze
        end.freeze
      end

      def serialize_children(children)
        if children.one?
          name, grandchildren = children.first
          return grandchildren.empty? ? name : {name => serialize_children(grandchildren)}.freeze
        end

        serialize_tree(children)
      end

      def normalize_state_entry(entry, label)
        case entry
        when Symbol
          return entry if SAFE_IDENTIFIER.match?(entry)
        when Hash
          unless entry.empty?
            return entry.each_with_object({}) do |(key, nested), copy|
              unless key.is_a?(Symbol) && SAFE_IDENTIFIER.match?(key)
                raise ArgumentError, "#{label} must be an Array of association specifications"
              end
              copy[key] = normalize_state_nested(nested, label)
            end.freeze
          end
        end

        raise ArgumentError, "#{label} must be an Array of association specifications"
      end

      def normalize_state_nested(value, label)
        case value
        when Array
          raise ArgumentError, "#{label} must be an Array of association specifications" if value.empty?

          value.map { |entry| normalize_state_entry(entry, label) }.freeze
        else
          normalize_state_entry(value, label)
        end
      end

      def find_target_in_specs(specs, model, target_name, prefix)
        specs.each do |entry|
          case entry
          when Symbol
            match = match_reflection_target(model, entry, target_name, prefix)
            return match if match
          when Hash
            entry.each do |name, nested|
              match = match_reflection_target(model, name, target_name, prefix)
              return match if match

              reflection = model.reflect_on_association(name)
              next unless reflection

              target_class = resolve_target_class(reflection)
              next unless target_class

              nested_specs = nested.is_a?(Array) ? nested : [nested]
              nested_match = find_target_in_specs(nested_specs, target_class, target_name, prefix + [reflection.name])
              return nested_match if nested_match
            end
          end
        end
        nil
      end

      def match_reflection_target(model, name, target_name, prefix)
        reflection = model.reflect_on_association(name)
        return nil unless reflection

        table_name = reflection_table_name(reflection)
        return nil unless reflection.name.to_s == target_name || table_name == target_name

        [prefix + [reflection.name], table_name || target_name]
      end

      def reflection_table_name(reflection)
        reflection.table_name.to_s
      rescue Associations::TargetClassNotFoundError
        nil
      end

      def resolve_target_class(reflection)
        reflection.target_class
      rescue Associations::TargetClassNotFoundError
        nil
      end
    end
    private_constant :EagerLoadSpec

    module NodeFreezer
      module_function

      def freeze_node(node)
        return node if deeply_frozen?(node)

        copy_node(node) { |child| freeze_node(child) }
      end

      def deeply_frozen?(node)
        case node
        when nil, true, false, Integer, Float, Symbol
          true
        when Arel::Nodes::SqlLiteral, String
          node.frozen?
        when Arel::BindValue
          node.frozen? && deeply_frozen?(node.name) && deeply_frozen?(node.value) && frozen_codec?(node.type)
        when Arel::Nodes::BindParam
          node.frozen? && deeply_frozen?(node.value)
        when Arel::Nodes::Casted
          node.frozen? && deeply_frozen?(node.value) && deeply_frozen?(node.attribute)
        when Arel::Nodes::Matches
          node.frozen? && deeply_frozen?(node.left) && deeply_frozen?(node.right) && deeply_frozen?(node.escape)
        when Arel::Nodes::Binary
          node.frozen? && deeply_frozen?(node.left) && deeply_frozen?(node.right)
        when Arel::Nodes::Unary
          node.frozen? && deeply_frozen?(node.expr)
        when Arel::Nodes::Nary
          node.frozen? && node.children.frozen? && node.children.all? { |child| deeply_frozen?(child) }
        when Arel::Nodes::NamedFunction
          node.frozen? && deeply_frozen?(node.expressions) && deeply_frozen?(node.name)
        when Arel::Nodes::Function
          node.frozen? && deeply_frozen?(node.expressions)
        when Arel::Attributes::Attribute
          node.frozen? && deeply_frozen?(node.name) && deeply_frozen?(node.relation)
        when Arel::Table
          node.frozen? && deeply_frozen?(node.name) && deeply_frozen?(node.table_alias) && frozen_codec?(node.type_caster)
        when Arel::SelectManager
          node.frozen? && deeply_frozen?(node.ast)
        when Arel::Nodes::SelectStatement
          node.frozen? &&
            deeply_frozen?(node.cores) &&
            deeply_frozen?(node.orders) &&
            deeply_frozen?(node.limit) &&
            deeply_frozen?(node.offset) &&
            deeply_frozen?(node.lock) &&
            deeply_frozen?(node.with)
        when Arel::Nodes::SelectCore
          node.frozen? &&
            deeply_frozen?(node.source) &&
            deeply_frozen?(node.set_quantifier) &&
            deeply_frozen?(node.optimizer_hints) &&
            deeply_frozen?(node.projections) &&
            deeply_frozen?(node.wheres) &&
            deeply_frozen?(node.groups) &&
            deeply_frozen?(node.havings) &&
            deeply_frozen?(node.windows) &&
            deeply_frozen?(node.comment)
        when Array
          node.frozen? && node.all? { |item| deeply_frozen?(item) }
        when Arel::Nodes::BoundSqlLiteral, Arel::Nodes::True, Arel::Nodes::False, Arel::Nodes::Distinct
          node.frozen?
        when Arel::Nodes::Node
          node.frozen? && node.instance_variables.all? { |ivar| deeply_frozen?(node.instance_variable_get(ivar)) }
        else
          false
        end
      end

      def frozen_codec?(codec)
        codec.nil? || (codec.is_a?(Types::Codec) && codec.frozen?)
      end

      def freeze_codec(codec)
        copy = ValueFreezer.freeze_copy(codec)
        return copy if copy.equal?(codec) || codec.singleton_methods.empty?

        # ValueFreezer uses dup, which drops per-instance serialization methods.
        result = codec.clone(freeze: false)
        copy.each_pair { |key, value| result[key] = value } if copy.is_a?(Struct)
        copy.instance_variables.each do |ivar|
          result.instance_variable_set(ivar, copy.instance_variable_get(ivar))
        end
        result.freeze
      end

      def copy_node(node)
        case node
        when Arel::Nodes::SqlLiteral
          Arel::Nodes::SqlLiteral.new(node, retryable: node.retryable).freeze
        when Arel::Nodes::Casted
          Arel::Nodes::Casted.new(yield(node.value), yield(node.attribute)).freeze
        when Arel::Nodes::Matches
          escape = node.escape ? yield(node.escape) : nil
          node.class.new(yield(node.left), yield(node.right), escape, node.case_sensitive).freeze
        when Arel::Nodes::Binary
          node.class.new(yield(node.left), yield(node.right)).freeze
        when Arel::Nodes::Unary
          node.class.new(yield(node.expr)).freeze
        when Arel::Nodes::Nary
          node.class.new(node.children.map { |child| yield(child) }.freeze).freeze
        when Arel::Nodes::NamedFunction
          copy = node.class.new(yield(node.name), yield(node.expressions))
          copy.distinct = node.distinct
          copy.freeze
        when Arel::Nodes::Function
          copy = node.class.new(yield(node.expressions))
          copy.distinct = node.distinct
          copy.freeze
        when Arel::Attributes::Attribute
          node.class.new(yield(node.relation), yield(node.name)).freeze
        when Arel::Table
          copy = node.class.allocate
          copy.instance_variable_set(:@name, yield(node.name))
          copy.instance_variable_set(:@table_alias, node.table_alias ? yield(node.table_alias) : nil)
          copy.instance_variable_set(:@type_caster, freeze_codec(node.type_caster))
          copy.freeze
        when Arel::SelectManager
          copy = node.class.allocate
          ast = yield(node.ast)
          copy.instance_variable_set(:@ast, ast)
          copy.instance_variable_set(:@ctx, ast.cores.last)
          copy.freeze
        when Arel::Nodes::SelectStatement
          copy = node.class.allocate
          copy.instance_variable_set(:@cores, yield(node.cores))
          copy.instance_variable_set(:@orders, yield(node.orders))
          copy.instance_variable_set(:@limit, yield(node.limit))
          copy.instance_variable_set(:@offset, yield(node.offset))
          copy.instance_variable_set(:@lock, yield(node.lock))
          copy.instance_variable_set(:@with, yield(node.with))
          copy.freeze
        when Arel::Nodes::SelectCore
          copy = node.class.allocate
          copy.instance_variable_set(:@source, yield(node.source))
          copy.instance_variable_set(:@set_quantifier, yield(node.set_quantifier))
          copy.instance_variable_set(:@optimizer_hints, yield(node.optimizer_hints))
          copy.instance_variable_set(:@projections, yield(node.projections))
          copy.instance_variable_set(:@wheres, yield(node.wheres))
          copy.instance_variable_set(:@groups, yield(node.groups))
          copy.instance_variable_set(:@havings, yield(node.havings))
          copy.instance_variable_set(:@windows, yield(node.windows))
          copy.instance_variable_set(:@comment, yield(node.comment))
          copy.freeze
        when Array
          node.map { |item| yield(item) }.freeze
        when Arel::Nodes::BindParam
          Arel::Nodes::BindParam.new(yield(node.value)).freeze
        when Arel::BindValue
          node.with(
            name: ValueFreezer.freeze_copy(node.name),
            value: ValueFreezer.freeze_copy(node.value),
            type: freeze_codec(node.type)
          )
        when Arel::Nodes::BoundSqlLiteral, Arel::Nodes::True, Arel::Nodes::False, Arel::Nodes::Distinct
          node.dup.freeze
        when Arel::Nodes::Node
          copy = node.class.allocate
          node.instance_variables.each do |ivar|
            copy.instance_variable_set(ivar, yield(node.instance_variable_get(ivar)))
          end
          copy.freeze
        else
          ValueFreezer.freeze_copy(node)
        end
      end
    end
    private_constant :NodeFreezer

    EMPTY_ARRAY = [].freeze
    private_constant :EMPTY_ARRAY

    class QueryState
      MEMBERS = %i[
        where_clause
        select_values
        joins_values
        includes_values
        preload_values
        group_values
        having_clause
        order_values
        limit_value
        offset_value
        distinct_value
        lock_value
        null_relation
      ].freeze
      private_constant :MEMBERS

      attr_reader(*MEMBERS)

      def self.members
        MEMBERS
      end

      def self.empty
        @empty ||= new(
          where_clause: WhereClause.empty,
          select_values: EMPTY_ARRAY,
          includes_values: EMPTY_ARRAY,
          preload_values: EMPTY_ARRAY,
          group_values: EMPTY_ARRAY,
          having_clause: WhereClause.empty,
          order_values: EMPTY_ARRAY,
          limit_value: nil,
          null_relation: false
        )
      end

      def initialize(
        where_clause:,
        order_values:,
        limit_value:,
        select_values: EMPTY_ARRAY,
        joins_values: EMPTY_ARRAY,
        includes_values: EMPTY_ARRAY,
        preload_values: EMPTY_ARRAY,
        group_values: EMPTY_ARRAY,
        having_clause: WhereClause.empty,
        offset_value: nil,
        distinct_value: nil,
        lock_value: nil,
        null_relation: false
      )
        unless where_clause.is_a?(WhereClause)
          raise ArgumentError, "where_clause must be a ValueRecord::Relation::WhereClause"
        end
        raise ArgumentError, "select_values must be an Array" unless select_values.is_a?(Array)
        if !joins_values.is_a?(Array) || (!joins_values.empty? && !joins_values.all?(Associations::JoinBuilder::Join))
          raise ArgumentError, "joins_values must be an Array of association joins"
        end
        frozen_includes = includes_values.equal?(EMPTY_ARRAY) ? EMPTY_ARRAY : EagerLoadSpec.normalize_state_values(includes_values, :includes_values)
        frozen_preloads = preload_values.equal?(EMPTY_ARRAY) ? EMPTY_ARRAY : EagerLoadSpec.normalize_state_values(preload_values, :preload_values)
        raise ArgumentError, "group_values must be an Array" unless group_values.is_a?(Array)
        unless having_clause.is_a?(WhereClause)
          raise ArgumentError, "having_clause must be a ValueRecord::Relation::WhereClause"
        end
        raise ArgumentError, "order_values must be an Array" unless order_values.is_a?(Array)
        validate_page_bound(:limit, limit_value)
        validate_page_bound(:offset, offset_value)
        unless distinct_value.nil? || distinct_value.equal?(true) || distinct_value.equal?(false)
          raise ArgumentError, "distinct must be true or false"
        end
        unless null_relation == true || null_relation == false
          raise ArgumentError, "null_relation must be true or false"
        end

        @where_clause = freeze_clause(where_clause)
        @select_values = freeze_node_array(select_values)
        @joins_values = if joins_values.empty?
          EMPTY_ARRAY
        elsif joins_values.frozen?
          joins_values
        else
          joins_values.dup.freeze
        end
        @includes_values = frozen_includes
        @preload_values = frozen_preloads
        @group_values = freeze_node_array(group_values)
        @having_clause = freeze_clause(having_clause)
        @order_values = freeze_node_array(order_values)
        @limit_value = limit_value
        @offset_value = offset_value
        @lock_value = LockClause.normalize(lock_value)
        @distinct_value = distinct_value
        @null_relation = null_relation
        freeze
      end

      def with(**changes)
        return self if changes.empty?

        changes.each_key do |key|
          raise ArgumentError, "unknown keyword: #{key.inspect}" unless MEMBERS.include?(key)
        end

        self.class.new(
          where_clause: changes.fetch(:where_clause, @where_clause),
          select_values: changes.fetch(:select_values, @select_values),
          joins_values: changes.fetch(:joins_values, @joins_values),
          includes_values: changes.fetch(:includes_values, @includes_values),
          preload_values: changes.fetch(:preload_values, @preload_values),
          group_values: changes.fetch(:group_values, @group_values),
          having_clause: changes.fetch(:having_clause, @having_clause),
          order_values: changes.fetch(:order_values, @order_values),
          limit_value: changes.fetch(:limit_value, @limit_value),
          offset_value: changes.fetch(:offset_value, @offset_value),
          distinct_value: changes.fetch(:distinct_value, @distinct_value),
          lock_value: changes.fetch(:lock_value, @lock_value),
          null_relation: changes.fetch(:null_relation, @null_relation)
        )
      end

      def replace_where_clause(clause)
        copy = dup
        copy.send(:set_where_clause, clause)
        copy.freeze
      end

      def replace_having_clause(clause)
        copy = dup
        copy.send(:set_having_clause, clause)
        copy.freeze
      end

      def replace_select_values(selects)
        copy = dup
        copy.send(:set_select_values, freeze_node_array(selects))
        copy.freeze
      end

      def replace_order_values(orders)
        copy = dup
        copy.send(:set_order_values, freeze_node_array(orders))
        copy.freeze
      end

      def replace_order_values_trusted(frozen_orders)
        copy = dup
        copy.send(:set_order_values, frozen_orders)
        copy.freeze
      end

      def replace_limit_value(value)
        validate_page_bound(:limit, value)
        copy = dup
        copy.send(:set_limit_value, value)
        copy.freeze
      end

      def replace_offset_value(value)
        validate_page_bound(:offset, value)
        copy = dup
        copy.send(:set_offset_value, value)
        copy.freeze
      end

      def distinct?
        @distinct_value == true
      end

      def members
        MEMBERS
      end

      def to_h
        {
          where_clause: @where_clause,
          select_values: @select_values,
          joins_values: @joins_values,
          includes_values: @includes_values,
          preload_values: @preload_values,
          group_values: @group_values,
          having_clause: @having_clause,
          order_values: @order_values,
          limit_value: @limit_value,
          offset_value: @offset_value,
          distinct_value: @distinct_value,
          lock_value: @lock_value,
          null_relation: @null_relation
        }
      end

      def deconstruct
        [
          @where_clause, @select_values, @joins_values, @includes_values,
          @preload_values, @group_values, @having_clause, @order_values,
          @limit_value, @offset_value, @distinct_value, @lock_value, @null_relation
        ]
      end

      def deconstruct_keys(keys)
        return to_h if keys.nil?

        to_h.slice(*keys)
      end

      def ==(other)
        other.instance_of?(self.class) &&
          @where_clause == other.where_clause &&
          @select_values == other.select_values &&
          @joins_values == other.joins_values &&
          @includes_values == other.includes_values &&
          @preload_values == other.preload_values &&
          @group_values == other.group_values &&
          @having_clause == other.having_clause &&
          @order_values == other.order_values &&
          @limit_value == other.limit_value &&
          @offset_value == other.offset_value &&
          @distinct_value == other.distinct_value &&
          @lock_value == other.lock_value &&
          @null_relation == other.null_relation
      end

      def eql?(other)
        other.instance_of?(self.class) &&
          @where_clause.eql?(other.where_clause) &&
          @select_values.eql?(other.select_values) &&
          @joins_values.eql?(other.joins_values) &&
          @includes_values.eql?(other.includes_values) &&
          @preload_values.eql?(other.preload_values) &&
          @group_values.eql?(other.group_values) &&
          @having_clause.eql?(other.having_clause) &&
          @order_values.eql?(other.order_values) &&
          @limit_value.eql?(other.limit_value) &&
          @offset_value.eql?(other.offset_value) &&
          @distinct_value.eql?(other.distinct_value) &&
          @lock_value.eql?(other.lock_value) &&
          @null_relation.eql?(other.null_relation)
      end

      def hash
        [
          self.class, @where_clause, @select_values, @joins_values,
          @includes_values, @preload_values, @group_values, @having_clause,
          @order_values, @limit_value, @offset_value, @distinct_value, @lock_value, @null_relation
        ].hash
      end

      private

      def set_where_clause(val) = @where_clause = val
      def set_having_clause(val) = @having_clause = val
      def set_select_values(val) = @select_values = val
      def set_order_values(val) = @order_values = val
      def set_limit_value(val) = @limit_value = val
      def set_offset_value(val) = @offset_value = val

      def copy_with(field, value)
        copy = dup
        copy.instance_variable_set(field, value)
        copy.freeze
      end

      def freeze_clause(clause)
        predicates = freeze_node_array(clause.predicates)
        predicates.equal?(clause.predicates) ? clause : WhereClause.from_trusted(predicates)
      end

      def freeze_node_array(values)
        return EMPTY_ARRAY if values.empty?
        return values if values.frozen? && values.all? { |node| NodeFreezer.deeply_frozen?(node) }

        values.map { |node| NodeFreezer.freeze_node(node) }.freeze
      end

      def validate_page_bound(name, value)
        return if value.nil? || (value.is_a?(Integer) && value >= 0)

        raise ArgumentError, "#{name} must be a non-negative Integer or nil"
      end
    end

    class WhereChain
      def initialize(relation)
        @relation = relation
        freeze
      end

      def missing(*associations)
        names = association_names(associations)
        relation = @relation.left_outer_joins(*names)
        filter_associations(relation, names) { |key| key.eq(nil) }
      end

      def associated(*associations)
        names = association_names(associations)
        joined = @relation.joins_values.filter_map { |join| join.name if join.path.one? }
        relation = @relation.joins(*(names - joined))
        filter_associations(relation, names) { |key| key.not_eq(nil) }
      end

      def not(*args, **kwargs)
        if args.empty? && kwargs.empty?
          raise ArgumentError, "where.not requires at least one condition"
        end

        @relation.__send__(:where_not, args, kwargs)
      end

      def ==(other)
        other.instance_of?(self.class) && @relation == other.instance_variable_get(:@relation)
      end

      def eql?(other)
        other.instance_of?(self.class) && @relation.eql?(other.instance_variable_get(:@relation))
      end

      def hash
        [self.class, @relation].hash
      end

      private

      def association_names(associations)
        raise ArgumentError, "expected at least one association" if associations.empty?

        associations.map do |name|
          unless name.is_a?(Symbol) || name.instance_of?(String)
            raise ArgumentError, "expected an association name, got #{name.inspect}"
          end
          name.to_sym
        end.uniq
      end

      def filter_associations(relation, names)
        predicates = names.map do |name|
          join = relation.joins_values.find { |entry| entry.path.one? && entry.name == name }
          reflection = relation.model.reflect_on_association(name)
          key = reflection.belongs_to? ? join.target_key : reflection.target_class.primary_key || join.target_key

          yield(join.table[key].freeze)
        end
        relation.where(*predicates)
      end
    end

    UNSPECIFIED = Object.new.freeze
    EMPTY_RESULT = [].freeze
    EMPTY_SQL = ""
    private_constant :UNSPECIFIED, :EMPTY_RESULT, :EMPTY_SQL

    include Calculations
    include FinderMethods
    include QueryCombinators

    attr_reader :model, :table, :state

    def initialize(model, table: nil, state: nil, executor: UNSPECIFIED, predicate_builder: UNSPECIFIED)
      @model = model
      @table = resolve_table(model, table)
      @state = resolve_state(state)
      @executor = resolve_executor(model, executor)
      @predicate_builder = resolve_predicate_builder(model, predicate_builder)
      freeze
    end

    def where_clause = @state.where_clause
    def select_values = @state.select_values
    def joins_values = @state.joins_values
    def includes_values = @state.includes_values
    def preload_values = @state.preload_values
    def group_values = @state.group_values
    def having_clause = @state.having_clause
    def order_values = @state.order_values
    def limit_value = @state.limit_value
    def offset_value = @state.offset_value
    def distinct_value = @state.distinct_value
    def lock_value = @state.lock_value
    def null_relation? = @state.null_relation

    def all
      self
    end

    def joins(*associations)
      add_joins(associations, :inner)
    end

    def left_joins(*associations)
      add_joins(associations, :left)
    end
    alias_method :left_outer_joins, :left_joins

    def includes(*associations)
      add_eager_loads(:includes_values, associations)
    end

    def preload(*associations)
      add_eager_loads(:preload_values, associations)
    end

    def where(*args, **kwargs)
      return WhereChain.new(self) if args.empty? && kwargs.empty?

      predicates = build_where_predicates(args, kwargs)
      return self if predicates.empty?

      existing = @state.where_clause.predicates
      combined = existing.empty? ? predicates.freeze : (existing + predicates).freeze
      with_state(@state.replace_where_clause(WhereClause.from_trusted(combined)))
    end

    def select(*columns, **aliases, &block)
      if block
        unless columns.empty? && aliases.empty?
          raise ArgumentError, "select cannot accept both column arguments and a block"
        end

        return to_a.select(&block).freeze
      end

      nodes = build_select_nodes(columns, aliases)
      raise ArgumentError, "select requires at least one column or a block" if nodes.empty?

      with_state(@state.with(select_values: @state.select_values + nodes))
    end

    # Replaces any prior projection (or clears back to SELECT table.* when called
    # with no arguments). Terminal column pluckers (e.g. #pluck) can replace a
    # relation's projection cleanly via #reselect or QueryState#select_values.
    def reselect(*columns, **aliases, &block)
      raise ArgumentError, "reselect does not accept a block" if block

      with_state(@state.with(select_values: build_select_nodes(columns, aliases)))
    end

    def group(*columns)
      return self if columns.empty?

      nodes = columns.map { |column| build_group_node(column) }
      with_state(@state.with(group_values: @state.group_values + nodes))
    end

    def having(*args, **kwargs)
      return self if args.empty? && kwargs.empty?

      predicates = build_condition_predicates(args, kwargs, clause: "having")
      return self if predicates.empty?

      existing = @state.having_clause.predicates
      combined = existing.empty? ? predicates.freeze : (existing + predicates).freeze
      with_state(@state.replace_having_clause(WhereClause.from_trusted(combined)))
    end

    def order(*args, **kwargs)
      return self if args.empty? && kwargs.empty?

      if kwargs.empty? && args.length == 1 && (arg = args[0]).is_a?(Symbol)
        existing = @state.order_values
        if existing.empty? && (list = cached_asc_order_list(arg))
          return with_state(@state.replace_order_values_trusted(list))
        end

        node = cached_order_node(arg, :asc) || build_order_node(arg, :asc)
        combined = existing.empty? ? [node].freeze : (existing.dup << node).freeze
        return with_state(@state.replace_order_values_trusted(combined))
      end

      nodes = build_order_nodes(args, kwargs)
      return self if nodes.empty?

      existing = @state.order_values
      combined = existing.empty? ? nodes.freeze : (existing + nodes).freeze
      with_state(@state.replace_order_values_trusted(combined))
    end

    def reorder(*args, **kwargs)
      with_state(@state.replace_order_values(build_order_nodes(args, kwargs).freeze))
    end

    def reverse_order
      return order(finder_order_columns.to_h { |column| [column, :desc] }) if order_values.empty?

      with_state(@state.replace_order_values(order_values.map { |node| freeze_node(node.reverse) }.freeze))
    end

    def limit(value)
      with_state(@state.replace_limit_value(value))
    end

    def offset(value)
      with_state(@state.replace_offset_value(value))
    end

    def distinct(value = true)
      raise ArgumentError, "distinct must be true or false" if value.nil?

      with_state(@state.with(distinct_value: value))
    end

    def lock(clause = true)
      with_state(@state.with(lock_value: clause))
    end

    def validate_lock!
      return unless lock_value
      if distinct_value || !group_values.empty? || !having_clause.empty? || select_values.any? { |node| aggregate_expression?(node) }
        raise ArgumentError, "locks cannot be combined with distinct, group, having or aggregates"
      end
    end

    def compiled_query
      if @executor.respond_to?(:compile)
        @executor.compile(self)
      else
        Executor.compile(self)
      end
    end

    def to_sql
      return EMPTY_SQL if null_relation?

      if @executor.respond_to?(:to_sql)
        @executor.to_sql(self)
      else
        Executor.to_sql(self)
      end
    end

    # Relation is a pure immutable query value with no hidden result cache:
    # every #to_a call executes the configured executor once and returns a fresh
    # frozen Array so repeated enumeration sees current rows and never mutates self.
    def to_a
      return EMPTY_RESULT if null_relation?

      if @executor.nil?
        label = model_label
        raise ConfigurationError, "no query executor configured for #{label}"
      end

      result = @executor.call(self)
      raise TypeError, "query executor must return an Array, got #{result.class}" unless result.is_a?(Array)

      result.frozen? ? result : result.dup.freeze
    end

    # Without a block, returns a lazy Enumerator that runs zero SQL until iterated.
    # Each iteration executes #to_a fresh under the same repeat-enumeration policy.
    def each(&block)
      unless block
        return Enumerator.new do |yielder|
          to_a.each { |record| yielder << record }
        end
      end

      to_a.each(&block)
      self
    end

    def ==(other)
      other.instance_of?(self.class) &&
        @model == other.model &&
        @table == other.table &&
        @state == other.state
    end

    def eql?(other)
      other.instance_of?(self.class) &&
        @model.eql?(other.model) &&
        @table.eql?(other.table) &&
        @state.eql?(other.state)
    end

    def hash
      [self.class, @model, @table, @state].hash
    end

    def inspect
      parts = ["model=#{model_label}", "table=#{@table.name.inspect}"]
      parts << "select=#{@state.select_values.size}" unless @state.select_values.empty?
      parts << "joins=#{joins_values.size}" unless joins_values.empty?
      parts << "includes=#{includes_values.size}" unless includes_values.empty?
      parts << "preload=#{preload_values.size}" unless preload_values.empty?
      parts << "where=#{@state.where_clause.predicates.size}" unless @state.where_clause.empty?
      parts << "group=#{@state.group_values.size}" unless @state.group_values.empty?
      parts << "having=#{@state.having_clause.predicates.size}" unless @state.having_clause.empty?
      parts << "order=#{@state.order_values.size}" unless @state.order_values.empty?
      parts << "limit=#{@state.limit_value.inspect}" unless @state.limit_value.nil?
      parts << "offset=#{offset_value}" unless offset_value.nil?
      parts << "distinct=#{distinct_value}" unless distinct_value.nil?
      parts << "none=true" if @state.null_relation
      "#<#{self.class} #{parts.join(" ")}>"
    end
    alias_method :to_s, :inspect

    private

    def model_label
      @model.respond_to?(:name) ? (@model.name || @model.inspect) : @model.inspect
    end

    def join_builder
      Associations::JoinBuilder.new(@model, @table)
    end

    def add_joins(associations, type)
      return self if associations.empty?

      joins = join_builder.build(joins_values, associations, type)
      with_state(@state.with(joins_values: joins))
    end

    def add_eager_loads(field, associations)
      return self if associations.empty?

      existing = @state.public_send(field)
      specs = EagerLoadSpec.build(existing, associations, @model)
      with_state(@state.with(field => specs))
    end

    def where_not(args, kwargs)
      if args.empty? && kwargs.size == 1 && trusted_predicate_builder?(@predicate_builder)
        kwargs.each do |col, val|
          if val.nil? && !@predicate_builder.custom_handlers? && (neq = @predicate_builder.nil_inequality_for_key(col))
            existing = @state.where_clause.predicates
            combined = existing.empty? ? [neq].freeze : (existing.dup << neq).freeze
            return with_state(@state.replace_where_clause(WhereClause.from_trusted(combined)))
          end
        end
      end

      predicates = build_where_predicates(args, kwargs)
      return self if predicates.empty?

      frozen_inverted = if predicates.size == 1 && (single = predicates.first).instance_of?(Arel::Nodes::Equality)
        [Arel::Nodes::NotEqual.new(single.left, single.right).freeze].freeze
      else
        WhereClause.from_trusted(predicates.freeze).invert.predicates
      end
      existing = @state.where_clause.predicates
      combined = existing.empty? ? frozen_inverted : (existing + frozen_inverted).freeze
      with_state(@state.replace_where_clause(WhereClause.from_trusted(combined)))
    end

    def with_state(new_state)
      instance = self.class.allocate
      instance.send(:initialize_spawned, @model, @table, new_state, @executor, @predicate_builder)
      instance.validate_lock!
      instance
    end

    def initialize_spawned(model, table, state, executor, predicate_builder)
      @model = model
      @table = table
      @state = state
      @executor = executor
      @predicate_builder = predicate_builder
      freeze
    end

    def build_where_predicates(args, kwargs)
      build_condition_predicates(args, kwargs, clause: "where")
    end

    def build_condition_predicates(args, kwargs, clause:)
      return build_hash_predicates(kwargs) if args.empty? && !kwargs.empty?

      predicates = []

      args.each do |arg|
        case arg
        when Hash
          predicates.concat(build_hash_predicates(arg))
        when Arel::Nodes::Node
          validate_predicate_node!(arg, clause: clause)
          predicates << freeze_node(arg)
        else
          raise ArgumentError, "unsupported #{clause} condition: #{arg.inspect} (expected Hash or ValueRecord::Arel::Nodes::Node)"
        end
      end

      predicates.concat(build_hash_predicates(kwargs)) unless kwargs.empty?
      predicates
    end

    def build_hash_predicates(conditions)
      return [] if conditions.empty?
      if conditions.size == 1
        has_nested_hash = false
        conditions.each_value { |value| has_nested_hash = value.is_a?(Hash) }
        return build_table_predicates(@table, conditions, @predicate_builder) unless has_nested_hash
      elsif !conditions.any? { |_, value| value.is_a?(Hash) }
        return build_table_predicates(@table, conditions, @predicate_builder)
      end

      seen = {}
      conditions.flat_map do |key, value|
        target, join = value.is_a?(Hash) ? resolve_predicate_target(key) : nil
        next Arel::Nodes::False.new.freeze if target && value.empty?

        attributes = target ? value : {key => value}
        table = target || @table
        attributes.each_key do |column|
          attribute = table[validate_column_name(column)]
          raise ArgumentError, "Duplicate column #{column} on #{table.name}" if seen[attribute]

          seen[attribute] = true
        end
        builder = join ? joined_predicate_builder(join) : @predicate_builder
        build_table_predicates(table, attributes, builder)
      end
    end

    def resolve_predicate_target(key)
      name = validate_column_name(key)
      return [@table, nil] if name == @table.name

      join = joins_values.find { |entry| entry.table_alias == name } || joined_table(name, allow_descendants: true)
      return [join.table, join] if join

      check_unjoined_eager_load!(name)

      # Let the base builder validate Hash values for columns such as jsonb.
      return if @predicate_builder

      raise UnknownColumnError, "Unknown table #{name.inspect}"
    end

    def check_unjoined_eager_load!(name)
      [[:includes, includes_values], [:preload, preload_values]].each do |clause, specs|
        match = EagerLoadSpec.find_target(specs, @model, name)
        next unless match

        path, table_name = match
        join_arg = EagerLoadSpec.format_path(path)
        raise ArgumentError,
          "cannot filter on #{clause} table #{table_name.inspect} without an explicit join; " \
          "#{clause} does not implicitly join associations — add .joins(#{join_arg}) or .left_joins(#{join_arg})"
      end
    end

    def joined_table(name, allow_descendants: false)
      matching = joins_values.select { |entry| entry.table_name == name }
      if matching.size > 1
        # A descendant self-join has its own alias. Independent roles remain ambiguous.
        if allow_descendants
          primary = matching.find { |entry| entry.effective_name == name }
          return primary if primary && matching.all? { |entry| entry.path.take(primary.path.size) == primary.path }
        end

        aliases = matching.map(&:effective_name).join(", ")
        raise ArgumentError, "Ambiguous table reference #{name.inspect}: joined via multiple paths (#{aliases})"
      end
      matching.first
    end

    def joined_predicate_builder(join)
      source = @executor.is_a?(Executor) ? @executor : @model
      cache = source.schema_cache if source.respond_to?(:schema_cache)
      return unless cache

      target = join.path.reduce(@model) { |model, name| model.reflect_on_association(name).target_class }
      primary_key = target.send(:schema_primary_key_override) if target.respond_to?(:schema_primary_key_override, true)
      registry = target.type_registry if target.respond_to?(:type_registry)
      registry = source.type_registry if registry.nil? || registry.equal?(Types.default_registry)
      attribute_types = target.explicit_attribute_types if target.respond_to?(:explicit_attribute_types)
      metadata = cache.fetch(join.table_name, primary_key: primary_key)
      PredicateBuilder.new(join.table, metadata, type_registry: registry, attribute_types:)
    end

    # True for a query with no condition, join, order or other clause yet.
    def unrestricted?
      @state.equal?(QueryState.empty)
    end

    def trusted_predicate_builder?(builder)
      builder.instance_of?(PredicateBuilder) ||
        (builder.respond_to?(:standard_predicate_builder?) && builder.standard_predicate_builder?)
    end

    def cached_order_node(column, direction)
      return nil unless trusted_predicate_builder?(@predicate_builder)

      @predicate_builder.order_node_for(column, direction)
    end

    def cached_asc_order_list(column)
      return nil unless trusted_predicate_builder?(@predicate_builder)

      @predicate_builder.asc_order_list_for(column)
    end

    def build_table_predicates(table, conditions, builder)
      if conditions.values.any? { |value| value.is_a?(Relation) && value.lock_value }
        raise ArgumentError, "locked relations cannot be used as subqueries"
      end
      if trusted_predicate_builder?(builder)
        conditions.each_key do |column|
          validate_query_column(column) unless builder.known_column?(column)
        end
        built = builder.build_from_hash(conditions)
        return built if !builder.custom_handlers? && built.all?(&:frozen?)

        return wrap_predicates(built)
      end

      conditions.each_key { |column| validate_query_column(column) }
      if builder.nil?
        conditions.map do |column, value|
          column_name = -validate_column_name(column)
          frozen_value = ValueFreezer.freeze_copy(value)
          bind_value = Arel::BindValue.new(name: column_name, value: frozen_value)
          bind_param = Arel::Nodes::BindParam.new(bind_value).freeze
          attribute = table[column_name].freeze
          Arel::Nodes::Equality.new(attribute, bind_param).freeze
        end
      elsif builder.respond_to?(:build_from_hash)
        wrap_predicates(builder.build_from_hash(conditions))
      else
        arity = builder.respond_to?(:arity) ? builder.arity : builder.method(:call).arity
        built = (arity == 2 || arity == -3) ? builder.call(table, conditions) : builder.call(conditions)
        wrap_predicates(built)
      end
    end

    def wrap_predicates(built)
      nodes = built.is_a?(Array) ? built : [built]
      return nodes if nodes.all? { |node| NodeFreezer.deeply_frozen?(node) }

      nodes.map { |node| freeze_node(node) }
    end

    def validate_column_name(column)
      column_name = if column.is_a?(Symbol)
        column.name
      elsif column.is_a?(String)
        column
      else
        raise ArgumentError, "invalid column name: #{column.inspect} (expected String or Symbol)"
      end

      raise ArgumentError, "column name cannot be empty" if column_name.empty?

      column_name
    end

    def freeze_node(node)
      NodeFreezer.freeze_node(node)
    end

    def build_select_nodes(columns, aliases)
      nodes = []

      columns.each do |column|
        case column
        when Hash
          nodes.concat(build_hash_select_nodes(column))
        else
          nodes << build_select_node(column)
        end
      end

      nodes.concat(build_hash_select_nodes(aliases)) unless aliases.empty?
      nodes
    end

    def build_hash_select_nodes(spec)
      spec.map { |source, alias_name| build_aliased_column(source, alias_name) }
    end

    def build_select_node(item)
      case item
      when Arel::Nodes::SqlLiteral
        raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in select; use ValueRecord::SqlExpression instead"
      when Symbol, String
        qualified = qualified_column(item)
        return qualified if qualified

        name = validate_select_identifier(item, role: "column")
        @table[-name].freeze
      when Arel::Nodes::As
        build_select_as_node(item)
      else
        build_select_expression(item)
      end
    end

    def build_select_expression(item)
      case item
      when Arel::Attributes::Attribute
        validate_select_attribute(item)
        freeze_node(item)
      when Arel::Nodes::Function
        validate_select_function(item)
        freeze_node(item)
      when Arel::Nodes::BoundSqlLiteral
        freeze_node(item)
      else
        raise ArgumentError, "unsupported select argument: #{item.inspect}"
      end
    end

    def build_select_as_node(node)
      expression = build_select_expression(node.left)
      alias_name = extract_select_alias(node.right)
      build_aliased_node(expression, alias_name)
    end

    def extract_select_alias(node)
      case node
      when Arel::Nodes::UnqualifiedColumn
        validate_select_identifier(node.name, role: "alias")
      when Arel::Nodes::SqlLiteral
        validate_select_alias_literal(node)
      else
        raise ArgumentError, "invalid select alias: #{node.inspect}"
      end
    end

    def validate_select_alias_literal(literal)
      name = literal.to_s
      raise ArgumentError, "invalid select alias: #{literal.inspect}" unless SAFE_IDENTIFIER.match?(name)

      name
    end

    def validate_select_attribute(attribute)
      validate_expression_attribute(attribute, clause: "select", allow_star: true)
    end

    def validate_expression_attribute(attribute, clause:, allow_star:)
      validate_attribute_relation(attribute.relation, clause: clause, context: attribute)

      name = attribute.name
      if name.is_a?(Arel::Nodes::SqlLiteral)
        return if allow_star && name.to_s == "*"

        raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
      end

      validated = validate_column_name(name)
      if validated == "*" || validated.include?("\0") || !/\S/.match?(validated)
        raise ArgumentError, "invalid #{clause} column: #{name.inspect}"
      end
    end

    def validate_attribute_relation(relation, clause:, context:)
      if relation.nil? || !relation.respond_to?(:name)
        raise ArgumentError, "invalid #{clause} attribute relation: #{context.inspect}"
      end

      case relation
      when Arel::Nodes::TableAlias
        validate_attribute_relation(relation.relation, clause: clause, context: context)
        alias_name = relation.name
        if alias_name.is_a?(Arel::Nodes::SqlLiteral)
          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
        end
        validate_relation_identifier!(alias_name, clause: clause, context: context)
      when Arel::Table
        if relation.name.is_a?(Arel::Nodes::SqlLiteral) || relation.table_alias.is_a?(Arel::Nodes::SqlLiteral)
          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
        end
        validate_relation_identifier!(relation.name, clause: clause, context: context)
        validate_relation_identifier!(relation.table_alias, clause: clause, context: context) unless relation.table_alias.nil?
      else
        if relation.name.is_a?(Arel::Nodes::SqlLiteral) ||
            (relation.respond_to?(:table_alias) && relation.table_alias.is_a?(Arel::Nodes::SqlLiteral))
          raise ArgumentError, "invalid #{clause} attribute relation: #{context.inspect}"
        end
      end
    end

    def validate_relation_identifier!(identifier, clause:, context:)
      name = identifier.is_a?(Symbol) ? identifier.name : identifier
      unless name.is_a?(String) && !name.empty? && !name.include?("\0") && /\S/.match?(name)
        raise ArgumentError, "invalid #{clause} attribute relation: #{context.inspect}"
      end
    end

    def validate_predicate_node!(node, clause:, allow_star: false)
      case node
      when nil, true, false, Integer, Float, Symbol, Arel::Nodes::BoundSqlLiteral,
           Arel::Nodes::BindParam, Arel::BindValue, Arel::Nodes::True, Arel::Nodes::False, Arel::Nodes::Distinct
        nil
      when Arel::Nodes::SqlLiteral
        return if allow_star && node.to_s == "*"

        raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
      when Arel::Attributes::Attribute
        validate_expression_attribute(node, clause: clause, allow_star: allow_star)
      when Arel::Table, Arel::Nodes::TableAlias
        validate_attribute_relation(node, clause: clause, context: node)
      when Arel::Nodes::Casted
        if node.value.is_a?(Arel::Nodes::SqlLiteral)
          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
        end
        validate_predicate_node!(node.attribute, clause: clause) unless node.attribute.nil?
      when Arel::Nodes::Quoted
        if node.expr.is_a?(Arel::Nodes::SqlLiteral)
          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
        end
      when Arel::Nodes::Function
        validate_expression_function(node, clause: clause, allow_star: node.is_a?(Arel::Nodes::Count))
      when Arel::Nodes::Matches
        validate_predicate_node!(node.left, clause: clause)
        validate_predicate_node!(node.right, clause: clause)
        validate_predicate_node!(node.escape, clause: clause) unless node.escape.nil?
      when Arel::Nodes::Binary
        validate_predicate_node!(node.left, clause: clause)
        validate_predicate_node!(node.right, clause: clause)
      when Arel::Nodes::Unary
        validate_predicate_node!(node.expr, clause: clause)
      when Arel::Nodes::Nary
        node.children.each { |child| validate_predicate_node!(child, clause: clause) }
      when Arel::SelectManager
        validate_predicate_node!(node.ast, clause: clause)
      when Arel::Nodes::SelectStatement
        node.cores.each { |core| validate_predicate_node!(core, clause: clause) }
        node.orders.each { |order| validate_ordering(order) }
        validate_predicate_node!(node.limit, clause: clause)
        validate_predicate_node!(node.offset, clause: clause)
        validate_predicate_node!(node.lock, clause: clause)
        validate_predicate_node!(node.with, clause: clause)
      when Arel::Nodes::SelectCore
        validate_predicate_node!(node.source, clause: clause)
        validate_predicate_node!(node.set_quantifier, clause: clause)
        validate_predicate_node!(node.optimizer_hints, clause: clause)
        node.projections.each { |proj| validate_predicate_node!(proj, clause: clause, allow_star: true) }
        node.wheres.each { |pred| validate_predicate_node!(pred, clause: clause) }
        node.groups.each { |grp| validate_predicate_node!(grp, clause: clause) }
        node.havings.each { |hav| validate_predicate_node!(hav, clause: clause) }
        node.windows.each { |win| validate_predicate_node!(win, clause: clause) }
        validate_predicate_node!(node.comment, clause: clause)
      when Array
        node.each { |item| validate_predicate_node!(item, clause: clause, allow_star: allow_star) }
      when String
        raise ArgumentError, "raw SQL is not supported in #{clause}; use ValueRecord::SqlExpression instead"
      when Arel::Nodes::Node
        node.instance_variables.each do |ivar|
          validate_predicate_node!(node.instance_variable_get(ivar), clause: clause)
        end
      end
    end

    def validate_select_function(node)
      validate_expression_function(node, clause: "select", allow_star: true)
    end

    def validate_expression_function(node, clause:, allow_star:)
      if node.is_a?(Arel::Nodes::Exists) && node.expressions.is_a?(Arel::Nodes::SelectStatement)
        return validate_predicate_node!(node.expressions, clause: clause)
      end

      if node.is_a?(Arel::Nodes::NamedFunction)
        validate_identifier_for(node.name, clause: clause, role: "function name")
      end

      unless node.expressions.is_a?(Array)
        raise ArgumentError, "unsupported #{clause} function expressions: #{node.expressions.inspect}"
      end

      node.expressions.each do |expr|
        case expr
        when Arel::Attributes::Attribute
          validate_expression_attribute(expr, clause: clause, allow_star: allow_star)
        when Arel::Nodes::Function
          validate_expression_function(expr, clause: clause, allow_star: allow_star)
        when Arel::Nodes::BoundSqlLiteral, Arel::Nodes::BindParam
          next
        when Arel::Nodes::Casted, Arel::Nodes::Quoted
          validate_predicate_node!(expr, clause: clause)
        when Arel::Nodes::SqlLiteral
          next if allow_star && expr.to_s == "*"

          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{clause}; use ValueRecord::SqlExpression instead"
        else
          raise ArgumentError, "unsupported #{clause} function argument: #{expr.inspect}"
        end
      end
    end

    def build_group_node(item)
      case item
      when Arel::Nodes::SqlLiteral
        raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in group; use ValueRecord::SqlExpression instead"
      when Symbol, String
        qualified = qualified_column(item)
        return qualified if qualified

        name = validate_identifier_for(item, clause: "group", role: "column")
        @table[-name].freeze
      when Arel::Attributes::Attribute
        validate_expression_attribute(item, clause: "group", allow_star: false)
        freeze_node(item)
      when Arel::Nodes::BoundSqlLiteral
        freeze_node(item)
      when Arel::Nodes::Function
        validate_expression_function(item, clause: "group", allow_star: false)
        freeze_node(item)
      else
        raise ArgumentError, "unsupported group argument: #{item.inspect}"
      end
    end

    def build_aliased_column(source, alias_name)
      qualified = qualified_column(source)
      return build_aliased_node(qualified, alias_name) if qualified

      source_name = validate_select_identifier(source, role: "column")
      build_aliased_node(@table[-source_name].freeze, alias_name)
    end

    def build_aliased_node(expression, alias_name)
      normalized_alias = validate_select_identifier(alias_name, role: "alias")
      alias_node = Arel::Nodes::UnqualifiedColumn.new(@table[-normalized_alias].freeze).freeze
      Arel::Nodes::As.new(expression, alias_node).freeze
    end

    def validate_select_identifier(value, role:)
      validate_identifier_for(value, clause: "select", role: role)
    end

    def validate_identifier_for(value, clause:, role:)
      unless value.is_a?(Symbol) || value.instance_of?(String)
        raise ArgumentError, "invalid #{clause} #{role}: #{value.inspect} (expected Symbol or String)"
      end

      name = value.to_s
      valid = if role == "column"
        ColumnName.valid?(name) && (value.is_a?(Symbol) || !name.include?(" "))
      else
        SAFE_IDENTIFIER.match?(name)
      end
      raise ArgumentError, "invalid #{clause} #{role}: #{value.inspect}" unless valid

      name
    end

    def qualified_column(value)
      return unless value.instance_of?(String) && value.include?(".")

      parts = value.split(".", -1)
      unless parts.size == 2 && parts.all? { |part| SAFE_IDENTIFIER.match?(part) }
        raise ArgumentError, "invalid qualified column"
      end

      freeze_node(Arel::Table.new(parts.first)[parts.last])
    end

    def build_order_nodes(args, kwargs)
      return build_hash_order_nodes(kwargs) if args.empty? && !kwargs.empty?

      nodes = []

      args.each do |arg|
        case arg
        when Symbol
          nodes << build_order_node(arg, :asc)
        when String
          attribute = qualified_column(arg)
          raise ArgumentError, "order strings must be qualified columns" unless attribute

          nodes << freeze_node(attribute.asc)
        when Arel::Nodes::BoundSqlLiteral
          nodes << freeze_node(arg.asc)
        when Hash
          nodes.concat(build_hash_order_nodes(arg))
        when Arel::Nodes::Ordering
          validate_ordering(arg)
          nodes << freeze_node(arg)
        else
          raise ArgumentError, "unsupported order argument: #{arg.inspect} (expected Symbol, Hash, or ValueRecord::Arel::Nodes::Ordering)"
        end
      end

      nodes.concat(build_hash_order_nodes(kwargs)) unless kwargs.empty?
      nodes
    end

    def build_hash_order_nodes(spec)
      spec.map { |column, direction| build_order_node(column, direction) }
    end

    def validate_ordering(node)
      if node.is_a?(Arel::Nodes::NullsFirst) || node.is_a?(Arel::Nodes::NullsLast)
        node = node.expr
      end
      unless node.is_a?(Arel::Nodes::Ascending) || node.is_a?(Arel::Nodes::Descending)
        raise ArgumentError, "expected an ascending or descending order"
      end

      case node.expr
      when Arel::Nodes::BoundSqlLiteral
        nil
      when Arel::Attributes::Attribute
        validate_expression_attribute(node.expr, clause: "order", allow_star: false)
      when Arel::Nodes::Function
        validate_expression_function(node.expr, clause: "order", allow_star: false)
      else
        raise ArgumentError, "raw SQL is not supported in order expressions"
      end
    end

    def validate_query_column(column)
      name = validate_column_name(column)
      if column.is_a?(Arel::Nodes::SqlLiteral) || !ColumnName.valid?(name)
        raise ArgumentError, "invalid column: #{column.inspect}"
      end

      name
    end

    def build_order_node(column, direction)
      normalized_direction = validate_order_direction(direction)
      if (cached = cached_order_node(column, normalized_direction))
        return cached
      end

      attribute = qualified_column(column)
      unless attribute
        column_name = validate_query_column(column)
        attribute = @table[column_name.frozen? ? column_name : -column_name].freeze
      end

      if normalized_direction == :asc
        Arel::Nodes::Ascending.new(attribute).freeze
      else
        Arel::Nodes::Descending.new(attribute).freeze
      end
    end

    def validate_order_direction(direction)
      return direction if direction == :asc || direction == :desc

      unless direction.is_a?(Symbol) || direction.instance_of?(String)
        raise ArgumentError, "invalid order direction: #{direction.inspect} (expected :asc or :desc)"
      end

      case direction.to_s.downcase
      when "asc"
        :asc
      when "desc"
        :desc
      else
        raise ArgumentError, "invalid order direction: #{direction.inspect} (expected :asc or :desc)"
      end
    end

    def resolve_table(model, table)
      resolved = if table.nil?
        unless model.respond_to?(:table_name)
          raise ArgumentError, "table is required when model does not respond to #table_name"
        end

        Arel::Table.new(model.table_name)
      elsif table.is_a?(Arel::Table)
        table
      else
        raise ArgumentError, "table must be a ValueRecord::Arel::Table"
      end

      freeze_node(resolved)
    end

    def resolve_state(state)
      return QueryState.empty if state.nil?
      return state if state.is_a?(QueryState)

      raise ArgumentError, "state must be a ValueRecord::Relation::QueryState"
    end

    def resolve_executor(model, executor)
      resolved = if executor.equal?(UNSPECIFIED)
        model.respond_to?(:query_executor) ? model.query_executor : nil
      else
        executor
      end

      validate_executor(resolved)
    end

    def resolve_predicate_builder(model, predicate_builder)
      resolved = if predicate_builder.equal?(UNSPECIFIED)
        model.respond_to?(:predicate_builder) ? model.predicate_builder : nil
      else
        predicate_builder
      end

      validate_predicate_builder(resolved)
    end

    def validate_executor(executor)
      return nil if executor.nil?
      return executor if executor.respond_to?(:call)

      raise ArgumentError, "executor must respond to #call"
    end

    def validate_predicate_builder(predicate_builder)
      return nil if predicate_builder.nil?
      if predicate_builder.respond_to?(:build_from_hash) || predicate_builder.respond_to?(:call)
        return predicate_builder
      end

      raise ArgumentError, "predicate_builder must respond to #call or #build_from_hash"
    end
  end
end
