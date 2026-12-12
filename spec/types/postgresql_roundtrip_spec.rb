# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/schema"
require "value_record/types"

RSpec.describe "PostgreSQL type round trips" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:registry) { ValueRecord::Types.default_registry }
  let(:columns) { ValueRecord::Schema::Introspector.new(adapter).inspect_table("codec_samples").columns }

  before(:context) { TestSupport::TestDatabase.ensure_database! }

  before do
    connection.exec("BEGIN")
    adapter.execute("SET LOCAL TIME ZONE 'America/New_York'")
    adapter.execute(<<~SQL)
      CREATE TABLE codec_samples (
        small smallint, medium integer, large bigint, amount numeric(38, 10),
        single_value real, double_value double precision, body text, title varchar(50),
        enabled boolean, born date, instant timestamptz, wall_time timestamp, guid uuid
      )
    SQL
  end

  after do
    connection.exec("ROLLBACK")
    connection.close
  end

  def round_trip(**inputs)
    binds = columns.map do |column|
      registry.for_column(column).serialize(inputs[column.name], field: column.name)
    end
    placeholders = (1..binds.size).map { |position| "$#{position}" }.join(", ")
    result = adapter.execute("INSERT INTO codec_samples VALUES (#{placeholders}) RETURNING *", binds)
    columns.zip(result.rows.fetch(0)).to_h do |column, value|
      [column.name, registry.for_column(column).deserialize(value, field: column.name)]
    end
  end

  it "preserves integer limits, exact numeric precision, floats, text, booleans, dates and UUIDs" do
    guid = "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"
    amount = BigDecimal("1234567890123456789012345678.1234567890")
    inputs = {
      small: -32768, medium: -2147483648, large: -9223372036854775808,
      amount:, single_value: 123.456, double_value: 123456.789,
      body: "", title: "東京", enabled: false, born: Date.new(2024, 2, 29), guid: guid.upcase
    }
    row = round_trip(**inputs)
    expect(row).to eql(inputs.merge(guid:, instant: nil, wall_time: nil))
    expect(row.fetch(:amount)).to be_instance_of(BigDecimal)
    expect(row.fetch(:single_value)).to be_instance_of(Float)
    expect(row.fetch(:double_value)).to be_instance_of(Float)
    expect(row.values).to all(be_frozen)

    maximums = {
      small: 32767, medium: 2147483647, large: 9223372036854775807,
      body: "café", title: "", enabled: true, born: Date.new(1950, 1, 1)
    }
    expect(round_trip(**maximums).slice(*maximums.keys)).to eql(maximums)
  end

  it "preserves NULL for every column" do
    expect(round_trip.values).to eq([nil] * 13)
  end

  it "normalizes instants across daylight saving changes and reads unzoned timestamps as UTC" do
    {
      "2025-03-09T01:59:59.999999-05:00" => Time.utc(2025, 3, 9, 6, 59, 59, 999999),
      "2025-03-09T03:00:00.000001-04:00" => Time.utc(2025, 3, 9, 7, 0, 0, 1),
      "2025-11-02T01:30:00.123456-04:00" => Time.utc(2025, 11, 2, 5, 30, 0, 123456),
      "2025-11-02T01:30:00.123456-05:00" => Time.utc(2025, 11, 2, 6, 30, 0, 123456),
      "2025-11-02T01:30:00.123456+05:30" => Time.utc(2025, 11, 1, 20, 0, 0, 123456)
    }.each do |input, expected|
      row = round_trip(instant: input, wall_time: expected)
      expect(row.fetch(:instant)).to eql(expected).and be_utc.and be_frozen
      expect(row.fetch(:wall_time)).to eql(expected).and be_utc.and be_frozen
    end
  end
end
