# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Implicit finder order" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) do
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = :ordered_samples
      klass.adapter = adapter
    end
  end
  before(:context) { TestSupport::TestDatabase.ensure_database! }
  before do
    connection.exec("BEGIN")
    connection.exec("CREATE TABLE ordered_samples (id integer PRIMARY KEY, created_at timestamp)")
    connection.exec("INSERT INTO ordered_samples VALUES (1, '2026-03-01'), (2, '2026-01-01'), (3, '2026-01-01')")
  end
  after do
    adapter.close
    connection.exec("ROLLBACK")
    connection.close
  end

  it "defaults to nil, inherits dynamically and permits an explicit nil override without SQL" do
    capture = adapter.capture_queries(include_schema: true) do
      expect(model.implicit_order_column).to be_nil
      child = Class.new(model)
      model.implicit_order_column = :created_at
      expect(child.implicit_order_column).to eq(:created_at)
      child.implicit_order_column = nil
      expect(child.implicit_order_column).to be_nil
      expect(model.implicit_order_column).to eq(:created_at)
      ["created_at;SELECT", "table.created_at", "", 1, ValueRecord::Arel.sql("created_at")].each do |column|
        expect { model.implicit_order_column = column }.to raise_error(ArgumentError)
      end
    end
    expect(capture.count).to eq(0)
  end

  it "orders first, last and reverse_order by the configured column then primary key" do
    model.implicit_order_column = :created_at
    expect(model.first.id).to eq(2)
    expect(model.first(2).map(&:id)).to eq([2, 3])
    expect(model.last.id).to eq(1)
    expect(model.last(2).map(&:id)).to eq([3, 1])
    expect(model.reverse_order.pluck(:id)).to eq([1, 3, 2])
    expect(model.limit(2).last.id).to eq(3)
    expect(model.order(id: :desc).first.id).to eq(3)
    expect(model.order(id: :desc).last.id).to eq(1)
  end

  it "does not affect take, find, find_by, materialization or keyset batches" do
    model.implicit_order_column = :created_at
    capture = adapter.capture_queries do
      model.take
      model.find(1)
      model.find([3, 1])
      model.find_by(id: 1)
      model.all.to_a
      expect(model.find_each(batch_size: 1).map(&:id)).to eq([1, 2, 3])
      expect(model.find_in_batches(batch_size: 2).map { |batch| batch.map(&:id) }).to eq([[1, 2], [3]])
    end
    expect(capture.application_events.map(&:sql).join).not_to include('"created_at" ASC', '"created_at" DESC')
  end

  it "works without a primary key and avoids repeating the primary key in its order" do
    model.primary_key = nil
    model.implicit_order_column = :created_at
    expect(model.first.created_at).to eq(Time.utc(2026, 1, 1))
    expect(model.last.created_at).to eq(Time.utc(2026, 3, 1))
    expect(model.reverse_order.to_sql).to end_with('ORDER BY "ordered_samples"."created_at" DESC')
    model.primary_key = :id
    model.implicit_order_column = :id
    expect(model.reverse_order.to_sql).to end_with('ORDER BY "ordered_samples"."id" DESC')
  end

  it "returns to the original primary-key first fast path after clearing the setting" do
    expect(model.first.id).to eq(1)
    model.implicit_order_column = "created_at"
    expect(model.first.id).to eq(2)
    model.implicit_order_column = nil
    expect(model.first.id).to eq(1)
  end
end
