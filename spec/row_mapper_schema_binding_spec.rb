# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::RowMapper, "schema binding" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) do
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence

      self.table_name = :people
      fields :code, :age
    end
  end

  let(:table) { ValueRecord::Schema::Cache.for_adapter(adapter).fetch(:people) }
  let(:mapper) { described_class.new(model:, table_metadata: table) }
  let(:code_codec) { ValueRecord::Types.default_registry.for_column(table.column!(:code)) }

  let(:custom_caster) do
    Class.new do
      def cast(value)
        value.to_s
      end
    end.new
  end

  before do
    connection.exec("CREATE TEMP TABLE people (code text PRIMARY KEY, age integer NOT NULL)")
    connection.exec_params("INSERT INTO people VALUES ($1, $2)", ["sam", 30])
    model.adapter = adapter
  end

  after { connection.close }

  it "protects the database key and uses it for updates and deletes with declared fields" do
    record = model.first!
    expect(model.primary_key).to eq(:code)
    expect(model.attribute_types.keys).to eq([:code, :age])
    expect { record.with(age: "not-an-int") }.to raise_error(ValueRecord::Types::CastError)
    expect { record.with(code: "other") }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
    expect(model.update!(record.with(age: 42)).age).to eq(42)
    model.delete!(record)
    expect(model.count).to eq(0)
  end

  it "binds missing codecs without replacing an explicit key on the fallback path" do
    model.fields :code, :age, primary_key: :age
    record = mapper.map(adapter.execute("SELECT * FROM people")).first
    expect(model.primary_key).to eq(:age)
    expect(model.attribute_types.keys).to eq(table.column_names)
    expect { record.with(age: "not-an-int") }.to raise_error(ValueRecord::Types::CastError)
  end

  def read_pg
    adapter.execute_raw("SELECT * FROM people") { |result| mapper.map_pg_result(result).first }
  end

  it "restores the inferred key after a schema change and respects a later explicit key" do
    read_pg
    model.bind_schema(table.column_names, primary_key: :id)
    expect { read_pg.with(code: "other") }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
    model.primary_key = :age
    expect { read_pg.with(age: 42) }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
  end

  it "fills in database codecs around a partial override before the first read" do
    model.attribute_types = {age: custom_caster}
    record = mapper.map(adapter.execute("SELECT * FROM people")).first
    expect(record.age).to eq("30")
    expect(model.primary_key).to eq(:code)
    expect(model.attribute_types).to eq(code: code_codec, age: custom_caster)
  end

  it "refreshes a warm PostgreSQL plan after a partial override and keeps it on repeated reads" do
    expect(read_pg.age).to eq(30)
    model.attribute_types = {age: custom_caster}
    2.times do
      expect(read_pg.age).to eq("30")
      expect(model.primary_key).to eq(:code)
      expect(model.attribute_types).to eq(code: code_codec, age: custom_caster)
    end
  end

  it "keeps field type overrides when a warm PostgreSQL plan must restore column order" do
    read_pg
    model.fields :age, :code, types: {age: custom_caster}
    record = read_pg
    expect(record.members).to eq(table.column_names)
    expect(record.age).to eq("30")
    expect(model.attribute_types).to eq(code: code_codec, age: custom_caster)
  end
end
