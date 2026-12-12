# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "bigdecimal"

RSpec.describe "ArrayCodec, Quoter numerics, Time microseconds, SqlExpression lexer, and DoS guards (P1 #43-#50, #53-#54)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "parses PostgreSQL array dimension prefixes like [0:1]={10,20} (P1 #43)" do
    int_array = ValueRecord::Types.default_registry.resolve!(type_name: :_int4)
    expect(int_array.deserialize("[0:1]={10,20}")).to eq([10, 20]).and be_frozen
    expect(int_array.deserialize("[1:2][-1:0]={{1,2},{3,4}}")).to eq([[1, 2], [3, 4]]).and be_frozen

    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      raw = adapter.execute("SELECT '[0:1]={10,20}'::int4[] AS nums").rows.first.first
      expect(int_array.deserialize(raw)).to eq([10, 20])
    end
  end

  it "preserves 2D jsonb[][] dimensions on create! while keeping 1D jsonb[] JSON arrays intact (P1 #44)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE jsonb_dims_test (id serial PRIMARY KEY, list jsonb[], grid jsonb[][])")

      model = Class.new(ValueRecord::Record) do
        table_name :jsonb_dims_test
        self.adapter = adapter
      end

      grid_value = [[{"a" => 1}, {"b" => 2}], [{"c" => 3}, {"d" => 4}]]
      list_value = [{"x" => 1}, [1, 2, 3], []]

      created = model.create!(list: list_value, grid: grid_value)
      expect(created.list).to eq(list_value)
      expect(created.grid).to eq(grid_value)

      ndims = connection.exec_params("SELECT array_ndims(grid), grid[1][2] FROM jsonb_dims_test WHERE id = $1", [created.id])
      expect(ndims.getvalue(0, 0).to_i).to eq(2)
      expect(JSON.parse(ndims.getvalue(0, 1))).to eq({"b" => 2})

      reloaded = model.find(created.id)
      expect(reloaded.grid).to eq(grid_value)
      expect(reloaded.list).to eq(list_value)
    end
  end

  it "quotes BigDecimal special values, Rational, and rejects Complex safely in Arel::Quoter (P1 #45)" do
    quoter = ValueRecord::Arel::Quoter.default

    expect(quoter.quote(BigDecimal("12.34"))).to eq("12.34")
    expect(quoter.quote(BigDecimal("NaN"))).to eq("'NaN'")
    expect(quoter.quote(BigDecimal("Infinity"))).to eq("'Infinity'")
    expect(quoter.quote(BigDecimal("-Infinity"))).to eq("'-Infinity'")
    expect(quoter.quote(Rational(3, 2))).to eq("(3::numeric / 2)")
    expect(quoter.quote(Rational(4, 1))).to eq("4")
    expect { quoter.quote(Complex(1, 2)) }.to raise_error(TypeError, /Complex/)

    # Verify PostgreSQL evaluates quoted Rational(3, 2) to 1.5 (not integer 1) and quoted NaN/Infinity cleanly
    TestSupport::TestDatabase.with_connection do |connection|
      val = connection.exec("SELECT #{quoter.quote(Rational(3, 2))}").getvalue(0, 0)
      expect(BigDecimal(val)).to eq(BigDecimal("1.5"))
      expect(connection.exec("SELECT #{quoter.quote(BigDecimal("NaN"))}::numeric").getvalue(0, 0)).to eq("NaN")
      expect(connection.exec("SELECT #{quoter.quote(BigDecimal("Infinity"))}::numeric").getvalue(0, 0)).to eq("Infinity")
    end
  end

  it "preserves microsecond precision when Adapter#encode serializes Time binds (P1 #46)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      instant = Time.utc(2025, 6, 15, 10, 20, 30, 654_321)
      result = adapter.execute("SELECT $1::timestamptz = '2025-06-15 10:20:30.654321+00'::timestamptz", [instant])
      expect(result.rows.first.first).to be(true)
    end
  end

  it "rejects deeply nested arrays with Types::CastError instead of SystemStackError (P1 #47)" do
    int_array = ValueRecord::Types.default_registry.resolve!(type_name: :_int4)
    deep_pg = ("{" * 5_000) + "1" + ("}" * 5_000)
    expect { int_array.deserialize(deep_pg) }.to raise_error(ValueRecord::Types::CastError)

    deep_ruby = 1
    100.times { deep_ruby = [deep_ruby] }
    expect { int_array.cast(deep_ruby) }.to raise_error(ValueRecord::Types::CastError)
  end

  it "allows valid PostgreSQL identifiers with $1, modulo x%d, and array slices arr[1:n] in SqlExpression (P1 #48-#50)" do
    # #48: identifier containing $1
    expr_ident = ValueRecord::SqlExpression.new("col$1 = ?", 42)
    expect(expr_ident.positional_binds).to eq([42])
    expect { ValueRecord::SqlExpression.new("col = $1", 42) }.to raise_error(ValueRecord::SqlExpressionError, /numbered/)

    # #49: modulo operator x%d without spaces
    expr_mod = ValueRecord::SqlExpression.new("x%d = ?", 0)
    expect(expr_mod.positional_binds).to eq([0])
    expect { ValueRecord::SqlExpression.new("x = %d", 0) }.to raise_error(ValueRecord::SqlExpressionError, /interpolation/)
    expect { ValueRecord::SqlExpression.new("x = %s", "a") }.to raise_error(ValueRecord::SqlExpressionError, /interpolation/)

    # #50: PostgreSQL array slice arr[1:n]
    expr_slice = ValueRecord::SqlExpression.new("arr[1:n] = ?", "{1,2}")
    expect(expr_slice.positional_binds).to eq(["{1,2}"])
    expect(expr_slice.named_binds).to eq({})

    # Named binds inside brackets still work: arr[:idx] and arr[:lo : :hi]
    expr_index = ValueRecord::SqlExpression.new("arr[:idx] = :val", idx: 1, val: "a")
    expect(expr_index.named_binds).to eq({idx: 1, val: "a"})

    expr_named_slice = ValueRecord::SqlExpression.new("arr[:lo : :hi]", lo: 1, hi: 3)
    expect(expr_named_slice.named_binds).to eq({lo: 1, hi: 3})
  end

  it "rejects huge digit strings and huge Rationals in sub-millisecond time without DoS (P1 #53)" do
    int_codec = ValueRecord::Types.default_registry.resolve!(type_name: :int8)
    dec_codec = ValueRecord::Types.default_registry.resolve!(type_name: :numeric)

    huge_digits = "9" * 1_500_000
    huge_rational = Rational(1, 2**220_000)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { int_codec.cast(huge_digits) }.to raise_error(ValueRecord::Types::CastError)
    expect { dec_codec.cast(huge_digits) }.to raise_error(ValueRecord::Types::CastError)
    expect { dec_codec.cast(huge_rational) }.to raise_error(ValueRecord::Types::CastError)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 0.2
  end

  it "delegates large Ruby Ranges in Arel::Predications#in and #not_in to BETWEEN instead of expanding elements (P1 #54)" do
    table = ValueRecord::Arel::Table.new(:users)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    in_node = table[:id].in(1..150_000)
    not_in_node = table[:id].not_in(1..150_000)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 0.1
    expect(in_node).to be_a(ValueRecord::Arel::Nodes::Between)
    expect(ValueRecord::Arel::Compiler.compile(table.project(table[:id]).where(in_node)).sql)
      .to eq('SELECT "users"."id" FROM "users" WHERE "users"."id" BETWEEN 1 AND 150000')
    expect(ValueRecord::Arel::Compiler.compile(table.project(table[:id]).where(not_in_node)).sql)
      .to eq('SELECT "users"."id" FROM "users" WHERE ("users"."id" < 1 OR "users"."id" > 150000)')
  end
end
