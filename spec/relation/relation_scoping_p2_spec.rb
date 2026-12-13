# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Relation and scope predicates" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  let(:item) { Class.new(ValueRecord::Record) { table_name :p2_items } }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      connection.exec(<<~SQL)
        CREATE TABLE p2_items (id integer PRIMARY KEY, code text, parent_id integer, payload jsonb, document json);
        INSERT INTO p2_items (id, code, parent_id, payload) VALUES
          (1, 'a', NULL, '[1,2]'), (2, 'b', 1, '[3,4]'), (3, 'c', 2, NULL);
      SQL
      item.adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    ensure
      connection.exec("ROLLBACK")
    end
  end

  describe "EXISTS" do
    let(:child) { ValueRecord::Arel::Table.new(:p2_items).alias("child") }
    let(:subquery) do
      ValueRecord::Arel::SelectManager.new(child).project(child[:id])
        .where(child[:parent_id].eq(item.arel_table[:id]))
        .where(child[:code].eq(ValueRecord::Arel::Nodes::BindParam.new("b")))
    end

    it "executes a correlated subquery with a bind" do
      query = item.where(subquery.exists)
      expect(query.to_sql).to include("EXISTS", "$1")
      expect(query.compiled_query.binds).to eq(["b"])
      expect(query.pluck(:id)).to eq([1])
    end

    it "supports both forms of negation" do
      [item.where(subquery.exists.not), item.where.not(subquery.exists)].each do |query|
        expect(query.to_sql).to match(/NOT.*EXISTS/)
        expect(query.order(:id).pluck(:id)).to eq([2, 3])
      end
    end

    it "rejects raw SQL inside the subquery" do
      subquery.where(ValueRecord::Arel.sql("TRUE"))
      expect { item.where(subquery.exists) }.to raise_error(ArgumentError, /raw Arel::Nodes::SqlLiteral/)
    end
  end

  describe "rewhere" do
    it "rejects repeated columns across positional and keyword hashes" do
      expect { item.all.rewhere({code: "a"}, code: "b") }.to raise_error(ArgumentError, /Duplicate column code/)
      expect { item.all.rewhere({"code" => "a"}, code: "b") }.to raise_error(ArgumentError, /Duplicate column code/)
      expect { item.all.rewhere({code: "a"}, {code: "b"}) }.to raise_error(ArgumentError, /Duplicate column code/)
    end

    it "checks columns within repeated table qualifiers" do
      expect { item.all.rewhere({p2_items: {code: "a"}}, p2_items: {"code" => "b"}) }
        .to raise_error(ArgumentError, /Duplicate column code/)
      expect(item.all.rewhere({p2_items: {code: "a"}}, p2_items: {id: 2}).pluck(:id)).to be_empty
    end
  end

  describe "scope" do
    it "accepts optional positional arguments on a non-lambda proc" do
      item.scope :recent, proc { |n = 5| limit(n) }
      expect(item.recent.limit_value).to eq(5)
      expect(item.recent(10).limit_value).to eq(10)
      expect(item.all.recent(2).limit_value).to eq(2)
    end

    it "accepts optional keywords on a non-lambda proc" do
      item.scope :capped, proc { |size: 5| limit(size) }
      expect(item.capped(size: 2).limit_value).to eq(2)
    end
  end

  describe "array predicates" do
    let(:arrays) { [[1, 2], [3, 4]] }

    it "binds each array as a JSON value for json and jsonb" do
      [:document, :payload].each do |column|
        query = item.where(column => arrays)
        expect(query.to_sql).to include("IN ($1, $2)")
        expect(query.compiled_query.binds).to eq(["[1,2]", "[3,4]"])
        expect(item.where.not(column => arrays).to_sql).to include("NOT IN ($1, $2)")
      end
      expect(item.where(payload: arrays).order(:id).pluck(:id)).to eq([1, 2])
    end

    it "handles SQL NULL alongside JSON arrays in both directions" do
      values = [[1, 2], [], nil]
      expect(item.where(payload: values).order(:id).pluck(:id)).to eq([1, 3])
      expect(item.where.not(payload: values).pluck(:id)).to eq([2])
    end

    it "rejects nested arrays for integer and text columns" do
      [:id, :code].each do |column|
        expect { item.where(column => arrays) }.to raise_error(ValueRecord::Types::CastError)
      end
    end
  end
end
