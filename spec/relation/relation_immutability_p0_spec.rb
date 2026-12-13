# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation do
  let(:table) { ValueRecord::Arel::Table.new("items") }
  let(:state) { described_class::QueryState.empty }

  context "with PostgreSQL" do
    before(:context) { TestSupport::TestDatabase.ensure_database! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        connection.exec("BEGIN")
        @adapter = ValueRecord::Adapter.from_connection(connection)
        @connection = connection
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    before do
      stub_const("Item", Class.new(ValueRecord::Record))
      stub_const("Label", Class.new(ValueRecord::Record))
      Item.adapter = @adapter
      Item.has_many :labels
      @connection.exec(<<~SQL)
        CREATE TABLE items (id bigint PRIMARY KEY, name text);
        INSERT INTO items VALUES (1, 'ax'), (2, 'bx');
      SQL
    end

    it "preserves both OR branches when the same column has different casters" do
      caster = Struct.new(:prefix) do
        def type_cast_for_database(_name, value) = prefix + value
      end
      a = ValueRecord::Arel::Table.new("items", type_caster: caster.new("a"))
      b = ValueRecord::Arel::Table.new("items", type_caster: caster.new("b"))
      x = Item.where(a[:name].eq("x"))
      y = Item.where(b[:name].eq("x"))
      expect(x.or(y).compiled_query.binds).to eq(["ax", "bx"])
      expect(x.or(y).order(:id).pluck(:id)).to eq([1, 2])
      expect(a).not_to eql(b)
      expect(a.hash).not_to eq(b.hash)
    end

    it "honors a joined model that disables composite primary key discovery" do
      @connection.exec(<<~SQL)
        CREATE TABLE labels (item_id bigint, code text, PRIMARY KEY (item_id, code));
        INSERT INTO labels VALUES (1, 'a');
      SQL
      Label.primary_key = nil
      expect(Item.joins(:labels).where(labels: {code: "a"}).pluck(:id)).to eq([1])
    end

    it "uses the target registry and gives explicit attribute types precedence" do
      @connection.exec(<<~SQL)
        CREATE TABLE labels (item_id bigint, code text, name text);
        INSERT INTO labels VALUES (2, 'A', 'b');
      SQL
      upper = Class.new(ValueRecord::Types::TextCodec) do
        def serialize(value) = value.upcase
      end
      lower = Class.new(ValueRecord::Types::TextCodec) do
        def serialize(value) = value.downcase
      end
      Label.type_registry = Label.type_registry.register(codec: lower.new(:lower), oid: 25)
      Label.attribute_types code: upper.new(:upper)
      query = Item.joins(:labels).where(labels: {code: "a", name: "B"})
      expect(query.compiled_query.binds).to eq(["A", "b"])
      expect(query.pluck(:id)).to eq([2])
    end
  end

  it "snapshots mutable table names and aliases" do
    name = +"items"
    as = +"inventory"
    source = ValueRecord::Arel::Table.new(name, as: as)
    query = described_class.new(Object, table: source)
    original = [query.to_sql, query.hash]
    name.replace("archive")
    as.replace("other")
    expect([query.to_sql, query.hash]).to eq(original)
    expect(source.name).to eq("items")
    expect(query.table.name).to be_frozen
    expect(source.table_alias).to be_frozen
  end

  it "copies predicates when a clause enters a relation" do
    predicate = table[:x].eq(1)
    clause = described_class::WhereClause.new([predicate])
    query = described_class.new(Object, table:, state: state.with(where_clause: clause))
    original = query.hash
    predicate.right = table[:x].eq(2).right
    expect(query.compiled_query.binds).to eq([1])
    expect(query.hash).to eq(original)
    expect(clause.predicates.first).to be_frozen
  end

  it "checks both clauses for mutable children when constructing query state" do
    predicate = table[:x].eq(1)
    clause = described_class::WhereClause.from_trusted([predicate].freeze)
    copy = state.with(where_clause: clause, having_clause: clause)
    [copy.where_clause, copy.having_clause].each do |stored|
      expect(stored.predicates.first).to be_frozen
      expect(stored.predicates.first.left).to be_frozen
    end
  end

  it "freezes OR groups and single and multiple predicate inversions" do
    left = described_class::WhereClause.new([table[:x].eq(1)])
    right = described_class::WhereClause.new([table[:x].eq(2)])
    group = left.or(right).predicates.first
    expect(group).to be_frozen
    expect(group.expr.children).to be_frozen
    expect(group.expr.children).to all(be_frozen)
    expect(left.invert.predicates.first).to be_frozen
    expect((left + right).invert.predicates.first.expr.children).to all(be_frozen)
  end

  it "copies replacement orders and their nodes" do
    order = table[:x].asc
    orders = [order]
    query = described_class.new(Object, table:, state: state.replace_order_values(orders))
    order.expr = table[:y]
    orders.clear
    expect(query.to_sql).to end_with('ORDER BY "items"."x" ASC')
    expect(query.order_values.first.expr).to be_frozen
  end

  let(:codec) do
    Struct.new(:offset, :options) do
      def serialize(value) = value + offset + options.fetch(:extra)
      def type_cast_for_database(_name, value) = serialize(value)
    end.new(10, {extra: 1})
  end

  it "copies mutable bind codecs including nested values" do
    bind = ValueRecord::Arel::BindValue.new(value: 1, type: codec)
    query = described_class.new(Object, table:).where(table[:x].eq(ValueRecord::Arel::Nodes::BindParam.new(bind)))
    original = query.hash
    codec.offset = 20
    codec.options[:extra] = 5
    expect(query.compiled_query.binds).to eq([12])
    expect(query.hash).to eq(original)
    expect(query.where_clause.predicates.first.right.value.type.options).to be_frozen
  end

  it "copies casters even on frozen tables" do
    source = ValueRecord::Arel::Table.new("items", type_caster: codec).freeze
    query = described_class.new(Object, table: source).where(source[:x].eq(1))
    original = query.hash
    codec.offset = 20
    codec.options[:extra] = 5
    expect(query.compiled_query.binds).to eq([12])
    expect(query.hash).to eq(original)
    expect(query.table.type_caster.options).to be_frozen
  end

  it "preserves singleton methods on copied codecs and casters" do
    custom = Object.new
    custom.instance_variable_set(:@prefix, +"a")
    def custom.serialize(value) = @prefix + value
    def custom.type_cast_for_database(_name, value) = serialize(value)

    source = ValueRecord::Arel::Table.new("items", type_caster: custom)
    bind = ValueRecord::Arel::BindValue.new(value: "y", type: custom)
    query = described_class.new(Object, table: source)
      .where(source[:name].eq("x"), source[:name].eq(ValueRecord::Arel::Nodes::BindParam.new(bind)))
    custom.instance_variable_get(:@prefix).replace("b")
    expect(query.compiled_query.binds).to eq(["ax", "ay"])
  end
end
