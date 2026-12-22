# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PostgreSQL time of day" do
  let(:codec) { ValueRecord::Types.default_registry.resolve!(:time) }

  it "registers scalar and array names and OIDs and leaves timetz unsupported" do
    registry = ValueRecord::Types.default_registry
    expect(registry.resolve!(1083)).to equal(codec)
    expect(registry.resolve!("time without time zone")).to equal(codec)
    expect(registry.resolve!(1183)).to equal(registry.resolve!(:_time))
    expect { registry.resolve!(:timetz) }.to raise_error(ValueRecord::Types::UnknownTypeError)
  end

  it "normalizes wall-clock values and truncates fractions to frozen UTC microseconds" do
    expected = Time.utc(2000, 1, 1, 13, 24, 35, 123456)
    inputs = ["13:24:35.123456789", Time.new(2026, 2, 3, 13, 24, 35 + Rational(123456789, 1_000_000_000), "+05:30"),
      DateTime.iso8601("2026-02-03T13:24:35.123456789-04:00")]
    inputs.each do |input|
      expect(codec.cast(input)).to eq(expected).and be_frozen.and be_utc
      expect(codec.serialize(input)).to eq("13:24:35.123456").and be_frozen
    end
    expect(codec.deserialize("13:24")).to eq(Time.utc(2000, 1, 1, 13, 24))
    expect(codec.deserialize(nil)).to be_nil
  end

  it "round trips PostgreSQL's end-of-day sentinel without changing ordinary midnight" do
    sentinel = codec.deserialize("24:00:00")
    expect(sentinel).to eq(Time.utc(2000, 1, 2)).and be_frozen
    expect(codec.serialize(sentinel)).to eq("24:00:00")
    expect(codec.serialize(Time.utc(2026, 1, 2))).to eq("00:00:00.000000")
  end

  it "rejects invalid inputs without exposing them" do
    ["24:00:01", "24:01", "25:00", "12:60", "12:00:60", "12:00Z", "secret", 12, Date.today].each do |input|
      expect { codec.cast(input) }.to raise_error(ValueRecord::Types::CastError)
    end
  end

  context "with a real table" do
    let(:connection) { TestSupport::TestDatabase.connect }
    let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
    let(:model) do
      Class.new(ValueRecord::Record).tap do |klass|
        klass.table_name = :time_samples
        klass.adapter = adapter
      end
    end

    before(:context) { TestSupport::TestDatabase.ensure_database! }
    before do
      connection.exec("BEGIN")
      connection.exec("CREATE TABLE time_samples (id serial PRIMARY KEY, starts_at time, slots time[])")
    end
    after do
      adapter.close
      connection.exec("ROLLBACK")
      connection.close
    end

    it "supports reads, filters, ranges, aggregates, writes and arrays" do
      morning = Time.utc(2000, 1, 1, 9, 30)
      ending = Time.utc(2000, 1, 2)
      row = model.create!(starts_at: "09:30", slots: ["09:30", "24:00", nil])
      expect(row.starts_at).to eq(morning).and be_frozen
      expect(row.slots).to eq([morning, ending, nil]).and be_frozen
      expect(row.slots).to all(be_frozen)
      expect(model.where(starts_at: "09:30").find(row.id)).to eq(row)
      expect(model.where(starts_at: "09:00".."10:00").pluck(:starts_at)).to eq([morning])
      expect(model.update!(row.with(starts_at: "24:00")).starts_at).to eq(ending)
      model.insert_all([{starts_at: "09:30", slots: ["09:30"]}])
      expect(model.minimum(:starts_at)).to eq(morning)
      expect(model.maximum(:starts_at)).to eq(ending)
      expect(model.where(starts_at: ending).count).to eq(1)
      expect(model.order(:id).pluck(:slots)).to eq([[morning, ending, nil], [morning]])
    end
  end
end
