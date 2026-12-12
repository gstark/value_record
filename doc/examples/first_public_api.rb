# frozen_string_literal: true

# Executable contract examples for ValueRecord's first public API.
# Uses a self-contained in-memory reference double under ContractReference
# so these examples run with pure Ruby and zero external gems.

module ContractReference
  class AssertionError < StandardError
  end

  Query = Data.define(:sql, :binds)

  class Store
    attr_reader :queries

    def initialize
      @tables = {}
      @queries = []
    end

    def seed(table_name, rows, clear_queries: true)
      @tables[table_name.to_s] = rows.map { |row| row.transform_keys(&:to_sym).freeze }
      @queries.clear if clear_queries
    end

    def delete_row(table_name, primary_key, key_value)
      rows = @tables.fetch(table_name.to_s)
      rows.reject! { |row| row.fetch(primary_key) == key_value }
    end

    def update(table_name, primary_key:, key_value:, changes:)
      binds = []
      assignments = changes.map do |column, value|
        binds << value
        %("#{column}" = $#{binds.length})
      end
      binds << key_value
      sql = %(UPDATE "#{table_name}" SET #{assignments.join(", ")} WHERE "#{table_name}"."#{primary_key}" = $#{binds.length} RETURNING *)
      @queries << Query.new(sql: sql.freeze, binds: binds.freeze)

      rows = @tables.fetch(table_name.to_s)
      index = rows.index { |row| row.fetch(primary_key) == key_value }
      return nil unless index

      updated = rows[index].merge(changes).freeze
      rows[index] = updated
      updated
    end

    def query_count
      @queries.length
    end

    def count_queries
      before = @queries.length
      result = yield
      [@queries.length - before, result, @queries[before..]]
    end

    def select(table_name, predicates:, orders:, limit: nil)
      sql, binds = build_select_sql(table_name, predicates: predicates, orders: orders, limit: limit)
      @queries << Query.new(sql: sql, binds: binds.freeze)

      matched = @tables.fetch(table_name.to_s).select { |row| row_matches?(row, predicates) }
      ordered = apply_orders(matched, orders)
      limit ? ordered.first(limit) : ordered
    end

    private

    def build_select_sql(table_name, predicates:, orders:, limit:)
      binds = []
      clauses = predicates.map do |predicate|
        column = %("#{table_name}"."#{predicate[:column]}")
        value = predicate[:value]

        if predicate[:negated]
          if value.nil?
            "#{column} IS NOT NULL"
          else
            binds << value
            "#{column} != $#{binds.length}"
          end
        elsif value.nil?
          "#{column} IS NULL"
        else
          binds << value
          "#{column} = $#{binds.length}"
        end
      end

      sql = "SELECT \"#{table_name}\".* FROM \"#{table_name}\""
      sql << " WHERE #{clauses.join(" AND ")}" unless clauses.empty?

      unless orders.empty?
        order_sql = orders.map { |col, dir| %("#{table_name}"."#{col}" #{dir.to_s.upcase}) }.join(", ")
        sql << " ORDER BY #{order_sql}"
      end

      sql << " LIMIT #{limit}" if limit
      [sql.freeze, binds]
    end

    def row_matches?(row, predicates)
      predicates.all? do |predicate|
        actual = row.fetch(predicate[:column])
        expected = predicate[:value]

        if predicate[:negated]
          actual != expected
        else
          actual == expected
        end
      end
    end

    def apply_orders(rows, orders)
      return rows if orders.empty?

      rows.sort do |left, right|
        comparison = 0
        orders.each do |column, direction|
          cmp = compare_values(left.fetch(column), right.fetch(column))
          cmp = -cmp if direction == :desc
          if cmp != 0
            comparison = cmp
            break
          end
        end
        comparison
      end
    end

    def compare_values(left, right)
      return 0 if left == right
      return 1 if left.nil?
      return -1 if right.nil?

      left <=> right
    end
  end

  module Assertions
    def assert(condition, message)
      raise AssertionError, message unless condition
    end

    def assert_equal(expected, actual, label)
      return if expected == actual

      raise AssertionError, "#{label}: expected #{expected.inspect}, got #{actual.inspect}"
    end

    def assert_raises(error_class, label)
      yield
      raise AssertionError, "#{label}: expected #{error_class} to be raised, nothing raised"
    rescue error_class => error
      error
    end
  end

  def self.store
    @store ||= Store.new
  end

  module ValueRecord
    class RecordNotFound < StandardError
    end

    class WhereChain
      def initialize(relation)
        @relation = relation
        freeze
      end

      def not(**conditions)
        @relation.send(:append_predicates, conditions, negated: true)
      end
    end

    class Relation
      def initialize(record_class, predicates: [], orders: [])
        @record_class = record_class
        @predicates = predicates.freeze
        @orders = orders.freeze
        freeze
      end

      def where(**conditions)
        return WhereChain.new(self) if conditions.empty?

        append_predicates(conditions, negated: false)
      end

      def order(**spec)
        validated = spec.map do |column, direction|
          dir = direction.to_sym
          unless dir == :asc || dir == :desc
            raise ArgumentError, "invalid order direction: #{direction.inspect}"
          end

          [column.to_sym, dir].freeze
        end
        self.class.new(@record_class, predicates: @predicates, orders: @orders + validated)
      end

      def first
        row = ContractReference.store.select(
          @record_class.table_name,
          predicates: @predicates,
          orders: @orders,
          limit: 1
        ).first
        row ? @record_class.send(:from_database, row) : nil
      end

      def first!
        record = first
        return record if record

        raise RecordNotFound, "Couldn't find #{@record_class.name}"
      end

      def respond_to_missing?(method_name, include_private = false)
        @record_class.scopes.key?(method_name) || super
      end

      def method_missing(method_name, *args, **kwargs, &block)
        scope_body = @record_class.scopes[method_name]
        return super unless scope_body

        relation = instance_exec(*args, **kwargs, &scope_body)
        unless relation.is_a?(Relation)
          raise TypeError, "scope #{method_name.inspect} must return a ValueRecord::Relation"
        end

        relation
      end

      private

      def append_predicates(conditions, negated:)
        added = conditions.map do |column, value|
          {column: column.to_sym, value: value, negated: negated}.freeze
        end
        self.class.new(@record_class, predicates: @predicates + added, orders: @orders)
      end
    end

    class Record
      class << self
        def table_name
          "#{name.split("::").last.downcase}s"
        end

        def primary_key
          :id
        end

        def all
          Relation.new(self)
        end

        def where(**conditions)
          all.where(**conditions)
        end

        def order(**spec)
          all.order(**spec)
        end

        def scopes
          @scopes ||= {}
        end

        def scope(name, body)
          scopes[name.to_sym] = body
          define_singleton_method(name) do |*args, **kwargs|
            all.public_send(name, *args, **kwargs)
          end
        end

        def find(id)
          record = where(primary_key => id).first
          return record if record

          raise RecordNotFound, "Couldn't find #{name} with '#{primary_key}'=#{id.inspect}"
        end

        def update!(record)
          unless record.instance_of?(self)
            raise TypeError, "expected #{name}, got #{record.class}"
          end

          return record if record.changes.empty?

          changed_values = record.changes.transform_values { |(_, current)| current }
          key_value = record.instance_variable_get(:@baseline).fetch(primary_key)
          updated_row = ContractReference.store.update(
            table_name,
            primary_key: primary_key,
            key_value: key_value,
            changes: changed_values
          )
          unless updated_row
            raise RecordNotFound, "Couldn't find #{name} with '#{primary_key}'=#{key_value.inspect}"
          end

          from_database(updated_row)
        end

        private

        def from_database(row)
          attributes = row.transform_keys(&:to_sym).freeze
          ensure_attribute_readers(attributes.keys)
          allocate_snapshot(attributes, baseline: attributes)
        end

        def allocate_snapshot(attributes, baseline:)
          instance = allocate
          instance.send(:initialize_snapshot, attributes, baseline)
          instance
        end

        def ensure_attribute_readers(keys)
          keys.each do |key|
            next if method_defined?(key)

            define_method(key) { @attributes.fetch(key) }
          end
        end
      end

      attr_reader :changes

      def with(**updates)
        updates.each_key do |key|
          unless @attributes.key?(key)
            raise ArgumentError, "unknown attribute: #{key.inspect}"
          end
        end

        self.class.send(:allocate_snapshot, @attributes.merge(updates), baseline: @baseline)
      end

      def ==(other)
        other.instance_of?(self.class) && @attributes == other.instance_variable_get(:@attributes)
      end

      def eql?(other)
        self == other
      end

      def hash
        [self.class, @attributes].hash
      end

      def to_h
        @attributes
      end

      def deconstruct_keys(_keys)
        @attributes
      end

      private

      def initialize_snapshot(attributes, baseline)
        @attributes = attributes.freeze
        @baseline = baseline.freeze
        @changes = compute_changes
        freeze
      end

      def compute_changes
        diff = {}
        @attributes.each do |key, current_value|
          original_value = @baseline.fetch(key)
          diff[key] = [original_value, current_value].freeze if current_value != original_value
        end
        diff.freeze
      end
    end
  end
end

ValueRecord = ContractReference::ValueRecord

class User < ValueRecord::Record
  scope :active, -> { where(active: true) }

  def full_name
    "#{first_name} #{last_name}"
  end
end

module ContractScenarios
  extend ContractReference::Assertions

  FIXTURE_USERS = [
    {id: 10, first_name: "Avery", last_name: "Chen", email: "avery@example.com", active: false},
    {id: 25, first_name: "Jordan", last_name: "Lee", email: nil, active: true},
    {id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true},
    {id: 57, first_name: "Morgan", last_name: "Patel", email: "morgan@example.com", active: true}
  ].freeze

  def self.reset_fixture
    ContractReference.store.seed("users", FIXTURE_USERS)
  end

  def self.successful_find_and_scoped_read
    # Class definition and scope declaration must execute zero queries.
    assert_equal 0, ContractReference.store.query_count, "queries after class definition"

    reset_fixture

    find_queries, user, find_sql = ContractReference.store.count_queries { User.find(42) }
    assert_equal 1, find_queries, "User.find(42) query count"
    assert_equal(
      'SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1',
      find_sql.first.sql,
      "User.find(42) SQL"
    )
    assert_equal [42], find_sql.first.binds, "User.find(42) binds"
    assert_equal User, user.class, "User.find return class"
    assert user.frozen?, "User.find must return a frozen record"

    # Reading fields and plain instance methods must never issue SQL.
    read_queries, summary = ContractReference.store.count_queries do
      [user.id, user.first_name, user.last_name, user.email, user.active, user.full_name, user.changes]
    end
    assert_equal 0, read_queries, "field and method reads query count"
    assert_equal [42, "Sam", "Rivera", "sam@example.com", true, "Sam Rivera", {}], summary, "user fields"
    assert user.changes.frozen?, "changes hash must be frozen"
    assert !user.respond_to?(:save), "User must not respond to save"
    assert !user.respond_to?(:reload), "User must not respond to reload"
    assert !user.respond_to?(:destroy), "User must not respond to destroy"
    assert !User.respond_to?(:default_scope), "User must not respond to default_scope"
    assert !User.respond_to?(:before_save), "User must not respond to before_save"
    assert !User.respond_to?(:after_save), "User must not respond to after_save"

    # Building scopes and query chains must execute zero queries and keep relations immutable.
    build_queries, (active_rel, filtered_rel, ordered_rel, composed_rel) = ContractReference.store.count_queries do
      r1 = User.active
      r2 = r1.where.not(email: nil)
      r3 = r2.order(id: :asc)
      r4 = User.where.not(email: nil).active.order(id: :asc)
      [r1, r2, r3, r4]
    end
    assert_equal 0, build_queries, "building lazy relation query count"
    [active_rel, filtered_rel, ordered_rel, composed_rel].each do |rel|
      assert_equal ValueRecord::Relation, rel.class, "relation class"
      assert rel.frozen?, "relation must be frozen"
    end
    assert active_rel.where.frozen?, "where chain proxy must be frozen"
    assert !active_rel.equal?(filtered_rel), "where.not returns a new Relation"
    assert !filtered_rel.equal?(ordered_rel), "order returns a new Relation"

    first_bang_queries, first_user, first_bang_sql = ContractReference.store.count_queries { ordered_rel.first! }
    assert_equal 1, first_bang_queries, "relation.first! query count"
    assert_equal(
      'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" IS NOT NULL ORDER BY "users"."id" ASC LIMIT 1',
      first_bang_sql.first.sql,
      "relation.first! SQL"
    )
    assert_equal [true], first_bang_sql.first.binds, "relation.first! binds"
    assert_equal User, first_user.class, "first! return class"
    assert first_user.frozen?, "first! must return a frozen record"
    assert_equal 42, first_user.id, "first! id"
    assert_equal user, first_user, "first! equals User.find(42)"

    first_queries, optional_user = ContractReference.store.count_queries { ordered_rel.first }
    assert_equal 1, first_queries, "relation.first query count"
    assert_equal User, optional_user.class, "first return class"
    assert optional_user.frozen?, "first must return a frozen record"
    assert_equal 42, optional_user.id, "first id"

    ContractReference.store.query_count
  end

  def self.successful_change_and_update
    reset_fixture

    user = User.find(42)

    edit_queries, renamed = ContractReference.store.count_queries do
      user.with(first_name: "Samuel")
    end
    assert_equal 0, edit_queries, "user.with query count"
    assert_equal User, renamed.class, "user.with return class"
    assert renamed.frozen?, "renamed record must be frozen"
    assert_equal "Sam", user.first_name, "original user.first_name unchanged"
    assert_equal({}, user.changes, "original user.changes unchanged")
    assert_equal "Samuel", renamed.first_name, "renamed.first_name"
    assert_equal "Samuel Rivera", renamed.full_name, "renamed.full_name"
    assert_equal Hash, renamed.changes.class, "changes return class"
    assert renamed.changes.frozen?, "changes hash must be frozen"
    assert_equal({first_name: ["Sam", "Samuel"]}, renamed.changes, "renamed.changes")
    assert renamed.changes[:first_name].frozen?, "changes diff tuple must be frozen"

    unknown_queries, = ContractReference.store.count_queries do
      assert_raises(ArgumentError, "user.with unknown attribute") do
        user.with(nickname: "Sammy")
      end
    end
    assert_equal 0, unknown_queries, "unknown attribute with query count"

    update_queries, saved, update_sql = ContractReference.store.count_queries do
      User.update!(renamed)
    end
    assert_equal 1, update_queries, "User.update! query count"
    assert_equal(
      'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *',
      update_sql.first.sql,
      "User.update! SQL updates only changed columns"
    )
    assert_equal ["Samuel", 42], update_sql.first.binds, "User.update! binds"
    assert_equal User, saved.class, "User.update! return class"
    assert saved.frozen?, "saved record must be frozen"
    assert_equal "Samuel", saved.first_name, "saved.first_name"
    assert_equal "Rivera", saved.last_name, "saved.last_name preserved"
    assert_equal({}, saved.changes, "saved.changes cleared")
    assert saved.changes.frozen?, "saved.changes must be frozen"

    # Short form from README: User.update!(user.with(first_name: "Samuel"))
    ContractReference.store.seed("users", FIXTURE_USERS, clear_queries: false)
    short_queries, short_saved, short_sql = ContractReference.store.count_queries do
      User.update!(user.with(first_name: "Samuel"))
    end
    assert_equal 1, short_queries, "short form update! query count"
    assert_equal(
      'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *',
      short_sql.first.sql,
      "short form update! SQL"
    )
    assert_equal ["Samuel", 42], short_sql.first.binds, "short form update! binds"
    assert_equal User, short_saved.class, "short form return class"
    assert short_saved.frozen?, "short form record must be frozen"
    assert_equal "Samuel", short_saved.first_name, "short form first_name"
    assert_equal({}, short_saved.changes, "short form changes")

    # Confirm the database actually reflects the updated value.
    reload_queries, persisted = ContractReference.store.count_queries { User.find(42) }
    assert_equal 1, reload_queries, "verification User.find(42) query count"
    assert_equal "Samuel", persisted.first_name, "persisted first_name"
    assert_equal "Rivera", persisted.last_name, "persisted last_name"
    assert_equal({}, persisted.changes, "persisted changes")

    ContractReference.store.query_count
  end

  def self.missing_row_errors
    reset_fixture

    find_queries, find_error, find_sql = ContractReference.store.count_queries do
      assert_raises(ValueRecord::RecordNotFound, "User.find(999_999)") do
        User.find(999_999)
      end
    end
    assert_equal 1, find_queries, "missing User.find query count"
    assert_equal ValueRecord::RecordNotFound, find_error.class, "missing User.find error class"
    assert_equal(
      'SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1',
      find_sql.first.sql,
      "missing User.find SQL"
    )
    assert_equal [999_999], find_sql.first.binds, "missing User.find binds"

    scoped_rel = User.active.where(email: "missing@example.com")
    assert_equal ValueRecord::Relation, scoped_rel.class, "missing scoped relation class"
    assert scoped_rel.frozen?, "missing scoped relation must be frozen"

    first_bang_queries, first_bang_error, first_bang_sql = ContractReference.store.count_queries do
      assert_raises(ValueRecord::RecordNotFound, "missing scoped first!") do
        scoped_rel.first!
      end
    end
    assert_equal 1, first_bang_queries, "missing scoped first! query count"
    assert_equal ValueRecord::RecordNotFound, first_bang_error.class, "missing scoped first! error class"
    assert_equal(
      'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" = $2 LIMIT 1',
      first_bang_sql.first.sql,
      "missing scoped first! SQL"
    )
    assert_equal [true, "missing@example.com"], first_bang_sql.first.binds, "missing scoped first! binds"

    first_queries, first_result = ContractReference.store.count_queries do
      scoped_rel.first
    end
    assert_equal 1, first_queries, "missing scoped first query count"
    assert_equal NilClass, first_result.class, "missing scoped first return class"
    assert_equal nil, first_result, "missing scoped first return value"

    # Load a snapshot, then remove the underlying row to simulate a concurrent delete.
    missing_user = User.find(42)
    ContractReference.store.delete_row("users", :id, 42)

    update_queries, update_error, update_sql = ContractReference.store.count_queries do
      assert_raises(ValueRecord::RecordNotFound, "User.update! on missing row") do
        User.update!(missing_user.with(first_name: "Ghost"))
      end
    end
    assert_equal 1, update_queries, "missing User.update! query count"
    assert_equal ValueRecord::RecordNotFound, update_error.class, "missing User.update! error class"
    assert_equal(
      'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *',
      update_sql.first.sql,
      "missing User.update! SQL"
    )
    assert_equal ["Ghost", 42], update_sql.first.binds, "missing User.update! binds"

    ContractReference.store.query_count
  end

  def self.unchanged_and_reverted_updates
    reset_fixture

    user = User.find(42)

    noop_queries, saved_unchanged = ContractReference.store.count_queries do
      User.update!(user)
    end
    assert_equal 0, noop_queries, "unchanged User.update! query count"
    assert_equal User, saved_unchanged.class, "unchanged User.update! return class"
    assert saved_unchanged.frozen?, "unchanged User.update! record must be frozen"
    assert_equal user, saved_unchanged, "unchanged User.update! equals original snapshot"
    assert_equal({}, saved_unchanged.changes, "unchanged User.update! changes")
    assert saved_unchanged.changes.frozen?, "unchanged User.update! changes must be frozen"

    revert_queries, reverted = ContractReference.store.count_queries do
      user.with(first_name: "Samuel").with(first_name: "Sam")
    end
    assert_equal 0, revert_queries, "round-trip revert with query count"
    assert_equal User, reverted.class, "reverted return class"
    assert reverted.frozen?, "reverted record must be frozen"
    assert_equal user, reverted, "reverted equals original snapshot"
    assert_equal({}, reverted.changes, "reverted.changes is empty")
    assert reverted.changes.frozen?, "reverted.changes must be frozen"

    reverted_update_queries, saved_reverted = ContractReference.store.count_queries do
      User.update!(reverted)
    end
    assert_equal 0, reverted_update_queries, "reverted User.update! query count"
    assert_equal User, saved_reverted.class, "reverted User.update! return class"
    assert saved_reverted.frozen?, "reverted User.update! record must be frozen"
    assert_equal user, saved_reverted, "reverted User.update! equals original snapshot"
    assert_equal({}, saved_reverted.changes, "reverted User.update! changes")
    assert saved_reverted.changes.frozen?, "reverted User.update! changes must be frozen"

    # Reverting one of two edited fields drops only the reverted key.
    partial_queries, partial = ContractReference.store.count_queries do
      user.with(first_name: "Samuel", last_name: "Ng").with(first_name: "Sam")
    end
    assert_equal 0, partial_queries, "partial revert with query count"
    assert_equal({last_name: ["Rivera", "Ng"]}, partial.changes, "partial revert changes")
    assert partial.changes.frozen?, "partial revert changes must be frozen"
    assert partial.changes[:last_name].frozen?, "partial revert diff tuple must be frozen"

    partial_update_queries, saved_partial, partial_sql = ContractReference.store.count_queries do
      User.update!(partial)
    end
    assert_equal 1, partial_update_queries, "partial revert update! query count"
    assert_equal(
      'UPDATE "users" SET "last_name" = $1 WHERE "users"."id" = $2 RETURNING *',
      partial_sql.first.sql,
      "partial revert update! SQL excludes reverted column"
    )
    assert_equal ["Ng", 42], partial_sql.first.binds, "partial revert update! binds"
    assert_equal({}, saved_partial.changes, "saved_partial.changes")

    ContractReference.store.query_count
  end
end

SCENARIOS = [
  :successful_find_and_scoped_read,
  :successful_change_and_update,
  :missing_row_errors,
  :unchanged_and_reverted_updates
].freeze

total_queries = 0
SCENARIOS.each do |scenario|
  queries = ContractScenarios.public_send(scenario)
  total_queries += queries
  puts "#{scenario}: OK (#{queries} queries)"
end
puts "Verified #{SCENARIOS.length} scenarios (#{total_queries} total queries)."
