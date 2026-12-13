# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PostgreSQL upsert conflict keys" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      example.run
    end
  end

  def items(definition)
    @connection.exec("CREATE TEMP TABLE items (id serial PRIMARY KEY, val text, code #{definition})")
    model = Class.new(ValueRecord::Record)
    model.table_name :items
    model.adapter = ValueRecord::Adapter.from_connection(@connection)
    model
  end

  def expect_duplicate(model, first, second, unique_by: :code)
    rows = [first.merge(val: "x"), second.merge(val: "y")]
    [1, 2].each do |batch_size|
      expect { model.upsert_all(rows, unique_by:, batch_size:) }
        .to raise_error(ArgumentError, /Duplicate conflict key/)
    end
    expect(@connection.exec("SELECT * FROM items").ntuples).to eq(0)
  end

  it "compares real keys at single precision" do
    model = items("real UNIQUE")
    expect_duplicate(model, {code: 16_777_216.0}, {code: 16_777_217.0})
    expect_duplicate(model, {code: -0.0}, {code: 0.0})
    expect_duplicate(model, {code: Float::NAN}, {code: "NaN"})
  end

  it "compares nested jsonb objects independent of key order and numeric scale" do
    model = items("jsonb UNIQUE")
    first = JSON.parse('{"a":[1,true,null],"b":2}')
    second = JSON.parse('{"b": 2, "a": [1.0, true, null]}')
    expect_duplicate(model, {code: first}, {code: second})
    expect_duplicate(model, {code: 1}, {code: BigDecimal("1.00")})
    expect_duplicate(model, {code: ValueRecord::Types::JSON_NULL}, {code: ValueRecord::Types::JSON_NULL})
    rows = [1, "1", true, [1, 2], [2, 1], nil, ValueRecord::Types::JSON_NULL].map { |code| {code:, val: "x"} }
    model.upsert_all(rows, unique_by: :code)
    expect(@connection.exec("SELECT * FROM items").ntuples).to eq(rows.size)
  end

  it "rounds timestamp ties away from the PostgreSQL epoch" do
    model = items("timestamp(0) UNIQUE")
    expect_duplicate(model, {code: "2025-01-01 00:00:00.1"}, {code: "2025-01-01 00:00:00.2"})
    expect_duplicate(model, {code: "2000-01-01 00:00:00.5"}, {code: "2000-01-01 00:00:01"})
    expect_duplicate(model, {code: "1999-12-31 23:59:59.5"}, {code: "1999-12-31 23:59:59"})
  end

  it "rounds timestamptz keys after converting to UTC" do
    model = items("timestamptz(3) UNIQUE")
    expect_duplicate(model, {code: "2025-01-01T00:59:59.999500+01:00"}, {code: "2025-01-01T00:00:00Z"})
    model.upsert_all([{code: "2025-01-01T00:00:00.000499Z", val: "x"},
      {code: "2025-01-01T00:00:00.000500Z", val: "y"}], unique_by: :code)
    expect(@connection.exec("SELECT * FROM items").ntuples).to eq(2)
  end

  it "treats omitted nullable keys like explicit NULL under NULLS NOT DISTINCT" do
    model = items("text UNIQUE NULLS NOT DISTINCT")
    expect_duplicate(model, {}, {})
    expect_duplicate(model, {code: nil}, {code: nil})
  end

  it "leaves omitted keys with database defaults to PostgreSQL" do
    model = items("uuid DEFAULT gen_random_uuid() UNIQUE NULLS NOT DISTINCT")
    model.upsert_all([{val: "x"}, {val: "y"}], unique_by: :code)
    expect(@connection.exec("SELECT DISTINCT code FROM items").ntuples).to eq(2)
  end

  it "compares the supplied part of a composite key with an implicit NULL" do
    model = items("text, tenant integer, UNIQUE NULLS NOT DISTINCT (code, tenant)")
    expect_duplicate(model, {tenant: 1}, {tenant: 1}, unique_by: [:code, :tenant])
    model.upsert_all([{tenant: 1, val: "x"}, {tenant: 2, val: "y"}], unique_by: [:code, :tenant])
    expect(@connection.exec("SELECT * FROM items").ntuples).to eq(2)
  end

  it "removes only spaces beyond the varchar character limit" do
    model = items("varchar(3) UNIQUE")
    expect_duplicate(model, {code: "ébc"}, {code: "ébc   "})
    model.upsert_all([{code: "a", val: "x"}, {code: "a ", val: "y"}], unique_by: :code)
    expect(@connection.exec("SELECT code FROM items").column_values(0)).to contain_exactly("a", "a ")
  end

  it "clips name keys at the last complete character within 63 bytes" do
    model = items("name UNIQUE")
    expect_duplicate(model, {code: "a" * 63}, {code: "a" * 64})
    expect_duplicate(model, {code: "é" * 31}, {code: "é" * 32})
  end

  it "normalizes signed zeros and NaNs inside double precision arrays" do
    model = items("float8[] UNIQUE")
    expect_duplicate(model, {code: [[-0.0, Float::NAN, nil]]}, {code: [[0.0, "NaN", nil]]})
  end

  it "rounds nested real array elements to single precision" do
    model = items("real[] UNIQUE")
    expect_duplicate(model, {code: [[16_777_216.0, -0.0]]}, {code: [[16_777_217.0, 0.0]]})
  end

  it "compares jsonb array elements without conflating JSON arrays with SQL dimensions" do
    model = items("jsonb[] UNIQUE")
    expect_duplicate(model, {code: [{"a" => 1, "b" => 2}]}, {code: [{"b" => 2, "a" => 1.0}]})
    matrix = ValueRecord::Types::DEFAULT_REGISTRY.resolve!(:_jsonb).deserialize("{{1,2}}")
    model.upsert_all([{code: matrix, val: "x"}, {code: [[1, 2]], val: "y"}], unique_by: :code)
    expect(@connection.exec("SELECT array_ndims(code) FROM items").column_values(0)).to contain_exactly("1", "2")
  end
end
