# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/relation/executor"
require "value_record/relation/finder_methods"
require "value_record/relation/predicate_builder"
require "value_record/relation/query_combinators"
require "value_record/relation/where_clause"
require "value_record/value_freezer"

module ValueRecord
  class Relation
    module NodeFreezer
      module_function

      def freeze_node(node)
        return node if node.frozen?

        case node
        when Arel::Nodes::Unary
          copy = node.dup
          copy.expr = freeze_node(copy.expr)
          copy.freeze
        when Arel::Nodes::Nary
          copy = node.dup
          copy.children.map! { |child| freeze_node(child) }
          copy.children.freeze
          copy.freeze
        when Arel::Nodes::Binary
          copy = node.dup
          copy.left = freeze_node(copy.left)
          copy.right = freeze_node(copy.right)
          copy.freeze
        when Arel::Attributes::Attribute
          copy = node.dup
          copy.name = freeze_node(node.name)
          copy.relation = copy.relation.frozen? ? copy.relation : copy.relation.dup.freeze
          copy.freeze
        when Array
          node.map { |item| freeze_node(item) }.freeze
        when Arel::Nodes::Node
          node.dup.freeze
        else
          ValueFreezer.freeze_copy(node)
        end
      end
    end
    private_constant :NodeFreezer

    QueryState = Data.define(:where_clause, :order_values, :limit_value, :offset_value, :distinct_value, :null_relation) do
      def self.empty
        @empty ||= new(
          where_clause: WhereClause.empty,
          order_values: [].freeze,
          limit_value: nil,
          null_relation: false
        )
      end

      def initialize(where_clause:, order_values:, limit_value:, offset_value: nil, distinct_value: nil, null_relation: false)
        unless where_clause.is_a?(WhereClause)
          raise ArgumentError, "where_clause must be a ValueRecord::Relation::WhereClause"
        end
        unless order_values.is_a?(Array)
          raise ArgumentError, "order_values must be an Array"
        end
        validate_page_bound(:limit, limit_value)
        validate_page_bound(:offset, offset_value)
        unless distinct_value.nil? || distinct_value.equal?(true) || distinct_value.equal?(false)
          raise ArgumentError, "distinct must be true or false"
        end
        unless null_relation == true || null_relation == false
          raise ArgumentError, "null_relation must be true or false"
        end

        frozen_orders = order_values.map { |node| NodeFreezer.freeze_node(node) }.freeze
        super(
          where_clause: where_clause,
          order_values: frozen_orders,
          limit_value: limit_value,
          offset_value: offset_value,
          distinct_value: distinct_value,
          null_relation: null_relation
        )
      end

      def distinct?
        distinct_value == true
      end

      private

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
    end

    UNSPECIFIED = Object.new.freeze
    EMPTY_RESULT = [].freeze
    EMPTY_SQL = ""
    private_constant :UNSPECIFIED, :EMPTY_RESULT, :EMPTY_SQL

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

    def where_clause
      @state.where_clause
    end

    def order_values
      @state.order_values
    end

    def limit_value
      @state.limit_value
    end

    def offset_value
      @state.offset_value
    end

    def distinct_value
      @state.distinct_value
    end

    def null_relation?
      @state.null_relation
    end

    def all
      self
    end

    def where(*args, **kwargs)
      return WhereChain.new(self) if args.empty? && kwargs.empty?

      predicates = build_where_predicates(args, kwargs)
      return self if predicates.empty?

      next_clause = @state.where_clause + WhereClause.new(predicates)
      with_state(@state.with(where_clause: next_clause))
    end

    def order(*args, **kwargs)
      return self if args.empty? && kwargs.empty?

      nodes = build_order_nodes(args, kwargs)
      return self if nodes.empty?

      with_state(@state.with(order_values: @state.order_values + nodes))
    end

    def reorder(*args, **kwargs)
      with_state(@state.with(order_values: build_order_nodes(args, kwargs)))
    end

    def reverse_order
      return order(resolve_primary_key! => :desc) if order_values.empty?

      with_state(@state.with(order_values: order_values.map(&:reverse)))
    end

    def limit(value)
      with_state(@state.with(limit_value: value))
    end

    def offset(value)
      with_state(@state.with(offset_value: value))
    end

    def distinct(value = true)
      raise ArgumentError, "distinct must be true or false" if value.nil?

      with_state(@state.with(distinct_value: value))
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
      unless result.is_a?(Array)
        raise TypeError, "query executor must return an Array, got #{result.class}"
      end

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
      parts << "where=#{@state.where_clause.predicates.size}" unless @state.where_clause.empty?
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

    def where_not(args, kwargs)
      predicates = build_where_predicates(args, kwargs)
      return self if predicates.empty?

      inverted = WhereClause.new(predicates).invert
      frozen_inverted = WhereClause.new(inverted.predicates.map { |node| freeze_node(node) })
      next_clause = @state.where_clause + frozen_inverted
      with_state(@state.with(where_clause: next_clause))
    end

    def with_state(new_state)
      self.class.new(
        @model,
        table: @table,
        state: new_state,
        executor: @executor,
        predicate_builder: @predicate_builder
      )
    end

    def build_where_predicates(args, kwargs)
      predicates = []

      args.each do |arg|
        case arg
        when Hash
          predicates.concat(build_hash_predicates(arg))
        when Arel::Nodes::Node
          predicates << freeze_node(arg)
        else
          raise ArgumentError, "unsupported where condition: #{arg.inspect} (expected Hash or ValueRecord::Arel::Nodes::Node)"
        end
      end

      predicates.concat(build_hash_predicates(kwargs)) unless kwargs.empty?
      predicates
    end

    def build_hash_predicates(conditions)
      return [] if conditions.empty?

      if @predicate_builder.nil?
        conditions.map do |column, value|
          column_name = validate_column_name(column)
          frozen_value = ValueFreezer.freeze_copy(value)
          bind_value = Arel::BindValue.new(name: column_name, value: frozen_value)
          bind_param = Arel::Nodes::BindParam.new(bind_value).freeze
          attribute = @table[column_name].freeze
          Arel::Nodes::Equality.new(attribute, bind_param).freeze
        end
      elsif @predicate_builder.respond_to?(:build_from_hash)
        wrap_predicates(@predicate_builder.build_from_hash(conditions))
      else
        arity = @predicate_builder.respond_to?(:arity) ? @predicate_builder.arity : @predicate_builder.method(:call).arity
        built = (arity == 2 || arity == -3) ? @predicate_builder.call(@table, conditions) : @predicate_builder.call(conditions)
        wrap_predicates(built)
      end
    end

    def wrap_predicates(built)
      nodes = built.is_a?(Array) ? built : [built]
      nodes.map { |node| freeze_node(node) }
    end

    def validate_column_name(column)
      unless column.is_a?(Symbol) || column.is_a?(String)
        raise ArgumentError, "invalid column name: #{column.inspect} (expected Symbol or String)"
      end

      column_name = column.to_s
      if column_name.empty?
        raise ArgumentError, "column name cannot be empty"
      end

      column_name
    end

    def freeze_node(node)
      NodeFreezer.freeze_node(node)
    end

    def build_order_nodes(args, kwargs)
      nodes = []

      args.each do |arg|
        case arg
        when Symbol
          nodes << build_order_node(arg, :asc)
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
      when Arel::Attributes::Attribute
        validate_order_column(node.expr.name)
      when String, Arel::Nodes::BoundSqlLiteral
        raise ArgumentError, "raw SQL is not supported in order expressions"
      end
    end

    def validate_order_column(column)
      name = validate_column_name(column)
      if column.is_a?(Arel::Nodes::SqlLiteral) || name == "*" || name.include?("\0") || name.strip.empty?
        raise ArgumentError, "invalid order column: #{column.inspect}"
      end

      name
    end

    def build_order_node(column, direction)
      column_name = validate_order_column(column)
      normalized_direction = validate_order_direction(direction)
      attribute = @table[-column_name].freeze

      if normalized_direction == :asc
        attribute.asc.freeze
      else
        attribute.desc.freeze
      end
    end

    def validate_order_direction(direction)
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

      resolved.frozen? ? resolved : resolved.dup.freeze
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
