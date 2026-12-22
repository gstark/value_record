# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Qualified columns and ordered expressions" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) { QualifiedOwner }

  before(:context) { TestSupport::TestDatabase.ensure_database! }
  before do
    connection.exec("BEGIN")
    connection.exec("CREATE TABLE qualified_owners (id integer PRIMARY KEY, name text, born date)")
    connection.exec("CREATE TABLE qualified_items (id integer PRIMARY KEY, owner_id integer, name integer, born timestamp, starts_at time)")
    connection.exec("INSERT INTO qualified_owners VALUES (1, 'Beta', '2020-01-02'), (2, 'Alpha', '2021-02-03')")
    connection.exec("INSERT INTO qualified_items VALUES (1, 1, 20, '2024-01-01 12:00', '09:30'), (2, 2, 10, '2025-01-01 13:00', '14:30')")
    stub_const("QualifiedOwner", Class.new(ValueRecord::Record))
    stub_const("QualifiedItem", Class.new(ValueRecord::Record))
    QualifiedOwner.table_name = :qualified_owners
    QualifiedOwner.adapter = adapter
    QualifiedOwner.has_many :items, class_name: "QualifiedItem", foreign_key: :owner_id
    QualifiedItem.table_name = :qualified_items
    QualifiedItem.adapter = adapter
  end
  after do
    adapter.close
    connection.exec("ROLLBACK")
    connection.close
  end

  it "quotes both identifiers across order, reorder, select, reselect, pluck, pick and group" do
    relation = model.order("qualified_items.name" => :desc).joins(:items)
    expect(relation.to_sql).to include('ORDER BY "qualified_items"."name" DESC')
    expect(relation.pluck("qualified_items.name")).to eq([20, 10])
    expect(relation.reorder("qualified_items.name").pick("qualified_owners.name")).to eq("Alpha")
    expect(relation.select("qualified_items.name").first.name).to eq(20)
    expect(relation.select(:id).reselect("qualified_items.name").first.name).to eq(20)
    expect(model.joins(:items).group("qualified_items.name").count).to eq({10 => 1, 20 => 1})
  end

  it "decodes qualified columns by their PostgreSQL types even with the same root column name" do
    result = model.joins(:items).order(:id).pluck("qualified_items.name", "qualified_items.born", "qualified_items.starts_at")
    expect(result).to eq([[20, Time.utc(2024, 1, 1, 12), Time.utc(2000, 1, 1, 9, 30)],
      [10, Time.utc(2025, 1, 1, 13), Time.utc(2000, 1, 1, 14, 30)]])
    expect(result.flatten).to all(be_frozen)
    expect(result.map { |row| row[1] }).to eq(QualifiedItem.order(:id).pluck(:born))
  end

  it "leaves missing table checks to PostgreSQL and rejects unsafe qualification before SQL" do
    expect { model.order("missing.name").to_a }.to raise_error(ValueRecord::InvalidStatementError)
  end

  it "rejects malformed qualification and raw SQL literals without SQL" do
    capture = adapter.capture_queries(include_schema: true) do
      ["a.b.c", "a.*", "a.b DESC", "a.b;SELECT 1", "a..b", ValueRecord::Arel.sql("qualified_items.name")].each do |name|
        %i[order reorder select reselect group pluck pick].each do |operation|
          expect { model.public_send(operation, name) }.to raise_error(ArgumentError)
        end
      end
    end
    expect(capture.count).to eq(0)
  end

  it "orders by bound expressions with reversible direction and ordered binds" do
    expression = ValueRecord::SqlExpression.new("CASE WHEN name = ? THEN 0 ELSE 1 END", "Beta")
    relation = model.where(ValueRecord::SqlExpression.new("id > ?", 0)).order(expression).limit(2)
    expect(relation.pluck(:name)).to eq(["Beta", "Alpha"])
    expect(relation.reverse_order.pluck(:name)).to eq(["Alpha", "Beta"])
    expect(relation.except(:limit).last.name).to eq("Alpha")
    expect(model.order(expression.desc).pluck(:name)).to eq(["Alpha", "Beta"])
    expect(model.order(expression.asc).pluck(:name)).to eq(["Beta", "Alpha"])
    expect(relation.compiled_query.binds).to eq([0, "Beta"])
    expect(relation.to_sql).to include("LIMIT 2")
    expect(relation.order_values).to all(be_frozen)
  end

  it "binds projection, where, having and ordering values in SQL order" do
    relation = model.where(ValueRecord::SqlExpression.new("id > ?", 0))
      .group("qualified_owners.name")
      .having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 0))
      .order(ValueRecord::SqlExpression.new("CASE WHEN name = ? THEN 0 ELSE 1 END", "Beta"))
      .limit(2)
    expression = ValueRecord::SqlExpression.new("name || ?", "!")
    expect(relation.pluck(expression)).to eq(["Beta!", "Alpha!"])
    expect(relation.select(expression).compiled_query.binds).to eq(["!", 0, 0, "Beta"])
  end
end
