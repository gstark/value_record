# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "update_all with SQL expressions" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) do
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = :counters
      klass.adapter = adapter
      klass.optimistic_locking
    end
  end

  def expression(...) = ValueRecord::SqlExpression.new(...)

  before(:context) { TestSupport::TestDatabase.ensure_database! }
  before do
    connection.exec("CREATE TEMPORARY TABLE counters (id integer PRIMARY KEY, name text, hits integer, lock_version integer NOT NULL DEFAULT 0)")
    connection.exec("INSERT INTO counters VALUES (1, 'Ann and Ann', 1), (2, 'Bob', 5)")
  end
  after { connection.close }

  it "assigns bound expressions beside plain values, with every bind in SQL order" do
    capture = adapter.capture_queries do
      count = model.where(hits: 1).update_all(
        name: expression("regexp_replace(name, ?, ?, 'gi')", "ann", "Eve"),
        hits: expression("CASE WHEN hits < :limit THEN hits + :step ELSE 0 END", limit: 3, step: 10)
      )
      expect(count).to eq(1)
    end

    expect(model.order(:id).pluck(:name, :hits)).to eq([["Eve and Eve", 11], ["Bob", 5]])
    expect(capture.application_events.map(&:sql).join).not_to include("Ann", "Eve")
    model.where(id: 2).update_all(name: "Robert", hits: expression("hits * ?", 2))
    expect(model.find(2)).to have_attributes(name: "Robert", hits: 10)
  end

  it "keeps every other rule of update_all" do
    capture = adapter.capture_queries do
      expect { model.where(id: 1).update_all(missing: expression("1")) }.to raise_error(ArgumentError, /Unknown column/)
      expect { model.where(id: 1).update_all(lock_version: expression("lock_version + 1")) }.to raise_error(ArgumentError, /locking column/)
      expect { model.update_all(hits: expression("0")) }.to raise_error(ArgumentError, /allow_unfiltered/)
    end
    expect(capture.count).to eq(0)
  end

  it "assigns an expression to every row when that is permitted" do
    expect(model.update_all({hits: expression("hits + ?", 1)}, allow_unfiltered: true)).to eq(2)
    expect(model.order(:id).pluck(:hits)).to eq([2, 6])
  end

  it "is not accepted by single-row writes" do
    expect { model.update!(1, hits: expression("hits + 1")) }.to raise_error(ValueRecord::Types::CastError)
    expect { model.create!(id: 3, hits: expression("1")) }.to raise_error(ValueRecord::Types::CastError)
  end
end
