# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "bigdecimal"

RSpec.describe "NaN dirty tracking, pre-1582 Date alignment, FloatCodec overflow, and non-finite PG rows (P2 #55-#57, #63)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "treats NaN == NaN in Record#changes so editing another column does not mark NaN dirty (P2 #55)" do
    model = Class.new(ValueRecord::Record) do
      fields :id, :score, :label
    end

    snap = model.send(:instantiate_snapshot, {id: 1, score: Float::NAN, label: "a"}, persisted: true)
    edited = snap.with(label: "b")

    expect(edited.changes.keys).to eq([:label])
    expect(edited.changes[:label]).to eq(["a", "b"])
    expect(edited.changed?(:score)).to be(false)
    expect(snap.with(score: Float::NAN).changed?).to be(false)
  end

  it "aligns pre-1582 Ruby Dates to proleptic Gregorian without shifting days on round-trip (P2 #56)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE historical_dates (id serial PRIMARY KEY, happened_on date)")

      model = Class.new(ValueRecord::Record) do
        table_name :historical_dates
        self.adapter = adapter
      end

      pre_1582 = Date.new(1500, 1, 1)
      created = model.create!(happened_on: pre_1582)
      reloaded = model.find(created.id)

      expect(created.happened_on).to eq(pre_1582)
      expect(reloaded.happened_on).to eq(pre_1582)
      expect(reloaded.happened_on.iso8601).to eq(pre_1582.gregorian.iso8601)
    end
  end

  it "rejects finite Integer, BigDecimal, and String values that overflow Float in FloatCodec (P2 #57)" do
    codec = ValueRecord::Types.default_registry.resolve!(:float8)

    expect { codec.cast(10**400) }.to raise_error(ValueRecord::Types::CastError)
    expect { codec.cast(BigDecimal("1e400")) }.to raise_error(ValueRecord::Types::CastError)
    expect { codec.cast("1e400") }.to raise_error(ValueRecord::Types::CastError)

    # Explicit non-finite Float/String still work
    expect(codec.cast(Float::INFINITY)).to eq(Float::INFINITY)
    expect(codec.cast("Infinity")).to eq(Float::INFINITY)
    expect(codec.cast("-Infinity")).to eq(-Float::INFINITY)
    expect(codec.cast("NaN")).to be_nan
  end

  it "deserializes valid PostgreSQL non-finite numeric/timestamptz/date and BC date rows without poisoning SELECT * (P2 #63)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE special_pg_rows (
          id serial PRIMARY KEY,
          amount numeric,
          happened_on date,
          happened_at timestamptz
        );
        INSERT INTO special_pg_rows (amount, happened_on, happened_at) VALUES
          ('NaN'::numeric, '0044-03-15 BC'::date, 'infinity'::timestamptz),
          ('Infinity'::numeric, 'infinity'::date, '-infinity'::timestamptz),
          ('-Infinity'::numeric, '-infinity'::date, '0044-03-15 12:00:00+00 BC'::timestamptz);
      SQL

      model = Class.new(ValueRecord::Record) do
        table_name :special_pg_rows
        self.adapter = adapter
      end

      rows = model.order(:id).to_a
      expect(rows.size).to eq(3)

      expect(rows[0].amount).to be_a(BigDecimal).and be_nan
      expect(rows[0].happened_on).to eq(Date.new(-43, 3, 15, Date::GREGORIAN))
      expect(rows[0].happened_at).to eq(Float::INFINITY)

      expect(rows[1].amount).to eq(BigDecimal::INFINITY)
      expect(rows[1].happened_on).to eq(Float::INFINITY)
      expect(rows[1].happened_at).to eq(-Float::INFINITY)

      expect(rows[2].amount).to eq(-BigDecimal::INFINITY)
      expect(rows[2].happened_on).to eq(-Float::INFINITY)
      expect(rows[2].happened_at).to eq(Time.utc(-43, 3, 15, 12, 0, 0))
    end
  end
end
