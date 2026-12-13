# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Row mapping and calculations" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) do
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence

      self.table_name = :items
    end.tap { |klass| klass.adapter = adapter }
  end

  after { connection.close }

  it "round trips a reversed text key through create, find, pluck and delete" do
    connection.exec("CREATE TEMP TABLE items (id text PRIMARY KEY)")
    reversed = Class.new do
      def cast(value) = value
      def serialize(value) = value.reverse
      def deserialize(value) = value.reverse
    end.new
    model.attribute_types = {id: reversed}
    created = model.create!(id: "ab")
    expect(connection.exec("SELECT id FROM items").values).to eq([["ba"]])
    expect(created.id).to eq("ab")
    found = model.find("ab")
    expect(found.id).to eq("ab")
    expect(model.pluck(:id)).to eq(["ab"])
    model.delete!(found)
    expect(model.count).to eq(0)
  end

  it "uses an explicit inet codec without a registry entry" do
    connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, address inet)")
    address = Class.new do
      def cast(value) = value
      def serialize(value) = value
      def deserialize(value) = value
    end.new
    model.attribute_types = {address: address}
    model.create!(id: 1, address: "192.0.2.1")
    found = model.find(1)
    expect(found.address).to eq("192.0.2.1")
    expect(model.where(address: found.address).pluck(:address)).to eq([found.address])
    updated = model.update!(found.with(address: "192.0.2.2"))
    expect(updated.address).to eq("192.0.2.2")
    model.delete!(updated)
    expect(model.count).to eq(0)
  end

  it "passes wire strings only to the overridden integer column and freezes decoded values" do
    connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, val integer, code integer)")
    connection.exec("INSERT INTO items VALUES (1, 23, 4)")
    wire = Class.new do
      def cast(value) = raise("unexpected cast")
      def deserialize(value, field:) = {field => value.reverse}
    end.new
    cast_only = Class.new do
      def cast(value) = value + 1
    end.new
    model.attribute_types = {val: wire, code: cast_only}
    mapper = ValueRecord::RowMapper.new(model:, table_metadata: model.table_metadata)
    records = [mapper.map(adapter.execute("SELECT * FROM items")).first]
    ["SELECT * FROM items", "SELECT code, val, id FROM items"].each do |sql|
      records << adapter.execute_raw(sql) { |result| mapper.map_pg_result(result).first }
    end
    records.each do |record|
      expect(record.id).to eq(1)
      expect(record.val).to eq(val: "32").and be_frozen
      expect(record.val[:val]).to be_frozen
      expect(record.code).to eq(5)
    end
    values = model.pluck(:id, :val, :code).first
    expect(values).to eq([1, {val: "32"}, 5])
    expect(values[1][:val]).to be_frozen
  end

  it "counts distinct selected pairs per group, including partially and fully NULL pairs" do
    connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, val integer, code text)")
    connection.exec("INSERT INTO items VALUES (1, 10, 'x'), (2, 10, 'x')")
    grouped = model.group(:val).select(:val, :code).distinct
    expect(grouped.count).to eq(10 => 1)
    expect(grouped.count(:all)).to eq(10 => 1)
    connection.exec("INSERT INTO items VALUES (3, 10, NULL), (4, NULL, NULL), (5, NULL, NULL), (6, 5, 'y')")
    expect(grouped.count).to eq(10 => 2, nil => 1, 5 => 1)
    expect(grouped.having(model.arel_table[:id].count.gteq(2)).order(:val).limit(1).count).to eq(10 => 2)
  end

  context "with a one-argument registry codec" do
    before do
      connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, code text)")
      codec = Class.new do
        def cast(value) = "cast-#{value}"
        def serialize(value) = "stored-#{value}"
        def deserialize(value) = value.delete_prefix("stored-cast-")
      end.new.freeze
      model.type_registry = ValueRecord::Types.default_registry.register(codec:, type_name: :text, oid: 25)
    end

    it "deserializes registry values on ordered and reordered reads" do
      connection.exec("INSERT INTO items VALUES (1, 'stored-cast-one')")
      expect(model.find(1).code).to eq("one").and be_frozen
      expect(model.select(:code, :id).first.code).to eq("one").and be_frozen
    end

    [:insert_all, :insert_all!].each do |operation|
      it "casts and serializes once for #{operation} and decodes RETURNING" do
        result = model.public_send(operation, [{id: 1, code: "one"}], returning: :*)
        expect(result.rows.first.code).to eq("one").and be_frozen
        expect(connection.exec("SELECT code FROM items").values).to eq([["stored-cast-one"]])
      end
    end

    it "casts and serializes once on an upsert conflict" do
      model.create!(id: 1, code: "one")
      result = model.upsert_all([{id: 1, code: "two"}], unique_by: :id, returning: :*)
      expect(result.rows.first.code).to eq("two").and be_frozen
      expect(connection.exec("SELECT code FROM items").values).to eq([["stored-cast-two"]])
    end
  end
end
