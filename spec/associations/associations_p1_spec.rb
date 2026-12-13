# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Association batching and join paths" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  def model(name, table)
    klass = stub_const(name, Class.new(ValueRecord::Record))
    klass.table_name = table
    klass.adapter = @adapter
    klass
  end

  def setup_keys(parent_type, child_type, parents, children = parents)
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE parents (id integer PRIMARY KEY, code #{parent_type});
      CREATE TEMP TABLE children (id integer PRIMARY KEY, parent_code #{child_type});
      INSERT INTO parents VALUES #{parents};
      INSERT INTO children VALUES #{children};
    SQL
    model("Parent", :parents)
    model("Child", :children)
    Parent.has_many :children, class_name: "Child", primary_key: :code, foreign_key: :parent_code
    Parent.has_one :child, primary_key: :code, foreign_key: :parent_code
    Child.belongs_to :parent, primary_key: :code, foreign_key: :parent_code
  end

  def expect_matching_keys(ids)
    children = Child.order(:id).includes(:parent).to_a
    expect(children.map { |row| row.association(:parent)&.id }).to eq(ids)
    parents = Parent.order(:id).includes(:child, :children).to_a
    expect(parents.map { |row| row.association(:child)&.id }).to eq(ids)
    expect(parents.map { |row| row.association(:children).map(&:id) }).to eq(ids.zip)
  end

  %w[text[] int4[]].each do |type|
    it "batches complete #{type} keys in both directions" do
      setup_keys(type, type, "(1, '{1,2}'), (2, '{3,4}')")
      expect_matching_keys([1, 2])
      capture = @adapter.capture_queries { expect_matching_keys([1, 2]) }
      expect(capture.schema_events).to be_empty
      expect(capture.application_events.size).to eq(5)
    end
  end

  [
    ["bigint", "numeric", "(1, 1), (2, 0)", "(1, 1.00), (2, -0.0)"],
    ["int4", "float8", "(1, 1), (2, 0)", "(1, 1.0), (2, '-0')"],
    ["float4", "numeric", "(1, 1.23456789), (2, 'NaN'), (3, 'Infinity'), (4, '-Infinity')", nil]
  ].each do |parent, child, values, other|
    it "matches #{parent} and #{child} keys in both directions" do
      setup_keys(parent, child, values, other || values)
      expect_matching_keys(other ? [1, 2] : [1, 2, 3, 4])
    end
  end

  %w[text varchar char(40)].each do |type|
    it "matches uppercase #{type} keys to UUIDs in both directions" do
      setup_keys("uuid", type, "(1, 'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11')")
      expect_matching_keys([1])
    end
  end

  {"bigint" => "42", "numeric" => "12.25", "date" => "2025-02-14"}.each do |type, value|
    it "matches #{type} and text keys in both directions" do
      setup_keys(type, "text", "(1, '#{value}')")
      expect_matching_keys([1])
    end
  end

  it "rejects multiple belongs_to targets for one explicit primary key" do
    setup_keys("text", "text", "(1, 'shared'), (2, 'shared')", "(1, 'shared')")
    expect { Child.includes(:parent).to_a }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, /multiple Parent rows for Child.parent/)
  end

  it "reserves the base table alias when joining a table of the same name" do
    setup_keys("integer", "integer", "(1, 7)")
    table = ValueRecord::Arel::Table.new(:children, as: :parents)
    relation = ValueRecord::Relation.new(Child, table: table).joins(:parent)
    expect(relation.to_a.map(&:id)).to eq([1])
  end

  it "rejects inner joins through a left join and allows the reverse" do
    setup_keys("integer", "integer", "(1, 7)")
    expect(Child.joins(:parent).left_outer_joins(parent: :children).to_a.map(&:id)).to eq([1])
    expect { Child.left_outer_joins(:parent).joins(parent: :children) }
      .to raise_error(ArgumentError, /parent.*left.*inner/)
  end
end
