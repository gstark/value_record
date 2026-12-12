# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "bigdecimal"

RSpec.describe "Stress-test retest follow-up fixes (6 items)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "binds Rational faithfully and rejects Complex before PostgreSQL in Arel predicates and Adapter#encode (item 1)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE rational_test (id serial PRIMARY KEY, d numeric, f double precision)")
      connection.exec("INSERT INTO rational_test (d, f) VALUES (1.5, 1.5), (2.0, 2.0)")

      model = Class.new(ValueRecord::Record) do
        table_name :rational_test
      end
      model.adapter = adapter
      t = model.arel_table

      # Arel predicate with bind_casted_literals
      rows = model.where(t[:d].eq(Rational(3, 2))).to_a
      expect(rows.size).to eq(1)
      expect(rows.first.d).to eq(BigDecimal("1.5"))

      # Direct Adapter#encode with Rational
      val = adapter.execute("SELECT $1::numeric", [Rational(3, 2)]).rows.first.first
      expect(BigDecimal(val)).to eq(BigDecimal("1.5"))

      # Complex rejected before hitting PostgreSQL
      expect(connection).not_to receive(:exec_params)
      expect(connection).not_to receive(:exec_prepared)
      expect(adapter.count_queries { expect { model.where(t[:f].eq(Complex(1, 2))).to_a }.to raise_error(TypeError, /Complex/) }).to eq(0)
      expect { adapter.execute("SELECT $1", [Complex(1, 2)]) }.to raise_error(TypeError, /Complex/)
    end
  end

  it "rejects oversized IntegerCodec strings in O(1) without full-string regex scanning (item 2)" do
    codec = ValueRecord::Types.default_registry.resolve!(:int8)
    huge = "9" * 1_500_000

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { codec.cast(huge) }.to raise_error(ValueRecord::Types::CastError)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 0.01
  end

  it "deserializes PostgreSQL empty nested array literals like {{}} and {{},{}} to [] while rejecting {{1},{}} (item 3)" do
    text_array = ValueRecord::Types.default_registry.resolve!(type_name: :_text)
    expect(text_array.deserialize("{{}}")).to eq([]).and be_frozen
    expect(text_array.deserialize("{{{}}}")).to eq([]).and be_frozen
    expect(text_array.deserialize("{{},{}}")).to eq([]).and be_frozen
    expect { text_array.deserialize("{{1},{}}") }.to raise_error(ValueRecord::Types::CastError)
  end

  it "supports valid PostgreSQL column names containing $ (e.g. col$1) in Record and Relation (item 4)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE dollar_cols (id serial PRIMARY KEY, col$1 integer NOT NULL)")
      connection.exec("INSERT INTO dollar_cols (col$1) VALUES (7), (9)")

      model = Class.new(ValueRecord::Record) do
        table_name :dollar_cols
      end
      model.adapter = adapter

      by_expr = model.where(ValueRecord::SqlExpression.new("col$1 = ?", 7)).to_a
      expect(by_expr.size).to eq(1)
      expect(by_expr.first.to_h[:"col$1"]).to eq(7)
      expect(by_expr.first.public_send(:"col$1")).to eq(7)

      by_hash = model.where("col$1": 9).to_a
      expect(by_hash.size).to eq(1)
      expect(by_hash.first.public_send(:"col$1")).to eq(9)
    end
  end

  it "preserves 2D jsonb arrays stored in a 1D-declared JSONB[] column across read and create! round-trip (item 5)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE jsonb_flex_dims (id serial PRIMARY KEY, docs jsonb[])")
      connection.exec(<<~SQL)
        INSERT INTO jsonb_flex_dims (docs)
        VALUES ('{{"{\\"a\\":1}","{\\"b\\":2}"},{"{\\"c\\":3}","{\\"d\\":4}"}}'::jsonb[])
      SQL

      model = Class.new(ValueRecord::Record) do
        table_name :jsonb_flex_dims
      end
      model.adapter = adapter

      first = model.first
      expect(first.docs).to eq([[{"a" => 1}, {"b" => 2}], [{"c" => 3}, {"d" => 4}]])

      copied = model.create!(docs: first.docs)
      expect(copied.docs).to eq(first.docs)

      ndims = connection.exec_params("SELECT array_ndims(docs) FROM jsonb_flex_dims WHERE id = $1", [copied.id]).getvalue(0, 0).to_i
      expect(ndims).to eq(2)

      # Mixed 1D jsonb[] with JSON arrays still works
      mixed = [{"foo" => "bar"}, [1, 2, 3], [], nil]
      one_d = model.create!(docs: mixed)
      expect(model.find(one_d.id).docs).to eq(mixed)
    end
  end

  it "refreshes Upserter::IndexCatalog automatically on live index DDL without manual schema_cache.invalidate (item 6)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE dyn_upsert (
          id serial PRIMARY KEY,
          code text NOT NULL,
          val text NOT NULL
        );
        CREATE UNIQUE INDEX idx_dyn_upsert_code ON dyn_upsert (code);
      SQL

      model = Class.new(ValueRecord::Record) do
        table_name :dyn_upsert
      end
      model.adapter = adapter

      # Warm IndexCatalog with initial index on :code
      model.upsert_all([{code: "k1", val: "v1"}], unique_by: :code)

      # Live index DDL without manually invalidating schema_cache
      connection.exec("DROP INDEX idx_dyn_upsert_code")
      connection.exec("CREATE UNIQUE INDEX idx_dyn_upsert_val ON dyn_upsert (val)")

      result = model.upsert_all([{code: "k2", val: "v1"}], unique_by: :val, returning: [:code, :val])
      expect(result.rows).to eq([{code: "k2", val: "v1"}])
    end
  end
end
