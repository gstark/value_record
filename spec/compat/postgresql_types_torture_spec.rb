# frozen_string_literal: true

require "bigdecimal"
require "date"
require "spec_helper"
require "support/test_database"
require "time"
require "value_record"

RSpec.describe "PostgreSQL 17 Active Record 8.1.4.1 type compatibility torture suite" do
  before(:context) do
    TestSupport::TestDatabase.ensure_database!
  end

  def with_transaction_adapter(time_zone: "UTC")
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      adapter.execute("SET LOCAL TIME ZONE '#{time_zone}'")
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK") unless connection.finished?
    end
  end

  def build_model(adapter, table)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = table
    klass.adapter = adapter
    klass
  end

  def expect_deeply_frozen(value)
    case value
    when Array
      expect(value).to be_frozen
      value.each { |item| expect_deeply_frozen(item) }
    when Hash
      expect(value).to be_frozen
      value.each do |key, item|
        expect(key).to be_frozen
        expect_deeply_frozen(item)
      end
    when nil, true, false, Integer, Float, Symbol
      expect(value).to be_frozen
    else
      expect(value).to be_frozen
    end
  end

  # Ported from activerecord/test/cases/adapters/postgresql/array_test.rb
  describe "PostgreSQL array quoting, escaping, and where semantics" do
    def create_array_table!(adapter)
      adapter.execute(<<~SQL)
        CREATE TABLE compat_pg_arrays (
          id bigserial PRIMARY KEY,
          tags text[],
          ratings integer[],
          grid text[][],
          matrix integer[][],
          cube text[][][],
          timestamps timestamptz[],
          decimals numeric(10, 2)[]
        )
      SQL
    end

    it "round-trips empty arrays, empty strings, literal NULL vs SQL NULL, special characters, and UTF-8" do
      with_transaction_adapter do |adapter|
        create_array_table!(adapter)
        model = build_model(adapter, "compat_pg_arrays")

        cases = [
          [],
          [""],
          ["", ""],
          ["1", "2", "", "4", "", "5"],
          ["NULL", nil, "null"],
          ["NULL", "NULL"],
          ["1", nil, nil],
          ['a"b', 'c\\d', "e,f", "{g}", "  spaced  ", "line1\nline2"],
          ["", "one{", "two}", 'three"', "four\\", "five ", "six\t", "seven\n", "eight,", "nine", "ten\r", "NULL"],
          ['hello_foo\\",bar,baz,\\', "val3_with_'_multiple_quote_'_chars", "{", "}", "this,has", 'some "s that need to be escaped"'],
          ["café", "日本語", "🚀", "nový", "ファイル"]
        ]

        cases.each do |expected|
          created = model.create!(tags: expected)
          reloaded = model.find(created.id)
          expect(created.tags).to eql(expected)
          expect(reloaded.tags).to eql(expected)
          expect_deeply_frozen(created.tags)
          expect_deeply_frozen(reloaded.tags)

          # Update from [] to target array (mirrors array_test.rb assert_cycle)
          blank = model.create!(tags: [])
          updated = model.update!(blank.with(tags: expected))
          expect(model.find(updated.id).tags).to eql(expected)
        end
      end
    end

    it "round-trips multi-dimensional string and integer arrays with empty strings, NULL strings, and SQL NULLs" do
      with_transaction_adapter do |adapter|
        create_array_table!(adapter)
        model = build_model(adapter, "compat_pg_arrays")

        string_grid = [["a", "b"], ["c", "d"]]
        tricky_grid = [["", "NULL"], [nil, "x,y"]]
        int_matrix = [[1, 2], [3, 4]]
        string_cube = [[["1", "2"], ["", "4"], ["    ", "5"]]]
        int_cube = [[[1], [7]], [[8], [10]]]

        record = model.create!(
          grid: string_grid,
          matrix: int_matrix,
          cube: string_cube
        )
        reloaded = model.find(record.id)

        expect(reloaded.grid).to eql(string_grid)
        expect(reloaded.matrix).to eql(int_matrix)
        expect(reloaded.cube).to eql(string_cube)
        expect_deeply_frozen(reloaded.grid)
        expect_deeply_frozen(reloaded.matrix)
        expect_deeply_frozen(reloaded.cube)

        tricky = model.create!(grid: tricky_grid, matrix: int_cube)
        reloaded_tricky = model.find(tricky.id)
        expect(reloaded_tricky.grid).to eql(tricky_grid)
        expect(reloaded_tricky.matrix).to eql(int_cube)
        expect_deeply_frozen(reloaded_tricky.grid)
        expect_deeply_frozen(reloaded_tricky.matrix)
      end
    end

    it "coerces integer, decimal, and timestamp array elements with microsecond precision" do
      with_transaction_adapter do |adapter|
        create_array_table!(adapter)
        model = build_model(adapter, "compat_pg_arrays")

        instant = Time.utc(2025, 6, 15, 12, 34, 56, 123)
        record = model.create!(
          ratings: ["1", 2, nil],
          decimals: ["12.50", BigDecimal("-0.25"), nil],
          timestamps: [instant, nil]
        )
        reloaded = model.find(record.id)

        expect(reloaded.ratings).to eql([1, 2, nil])
        expect(reloaded.decimals).to eql([BigDecimal("12.50"), BigDecimal("-0.25"), nil])
        expect(reloaded.timestamps).to eql([instant, nil])
        expect(reloaded.timestamps.first.usec).to eq(123)
        expect_deeply_frozen(reloaded.ratings)
        expect_deeply_frozen(reloaded.decimals)
        expect_deeply_frozen(reloaded.timestamps)
      end
    end

    it "enforces deep immutability and isolates caller arrays on create, with, and reload" do
      with_transaction_adapter do |adapter|
        create_array_table!(adapter)
        model = build_model(adapter, "compat_pg_arrays")

        inner = +"ruby"
        nested_row = [inner, +"postgres"]
        caller_grid = [nested_row]
        caller_tags = [+"alpha", +"beta"]

        record = model.create!(tags: caller_tags, grid: caller_grid)
        expect(caller_tags).not_to be_frozen
        expect(caller_grid).not_to be_frozen
        expect(nested_row).not_to be_frozen
        expect(inner).not_to be_frozen

        inner.replace("mutated")
        nested_row << "extra"
        caller_tags.first.replace("tampered")
        caller_tags << "gamma"

        expect(record.tags).to eql(["alpha", "beta"])
        expect(record.grid).to eql([["ruby", "postgres"]])
        expect_deeply_frozen(record.tags)
        expect_deeply_frozen(record.grid)

        reloaded = model.find(record.id)
        expect { reloaded.tags << "x" }.to raise_error(FrozenError)
        expect { reloaded.tags.first << "x" }.to raise_error(FrozenError)
        expect { reloaded.grid.first << "x" }.to raise_error(FrozenError)
        expect { reloaded.grid.first.first << "x" }.to raise_error(FrozenError)

        # Updating via with() uses a fresh frozen copy without mutating the original snapshot
        updated_tags = [+"one", +"two", +"three"]
        draft = reloaded.with(tags: updated_tags)
        updated_tags.first.replace("changed")
        saved = model.update!(draft)

        expect(reloaded.tags).to eql(["alpha", "beta"])
        expect(saved.tags).to eql(["one", "two", "three"])
        expect(saved.changed?).to be(false)
        expect_deeply_frozen(saved.tags)
      end
    end

    it "matches array columns by equality in where and where.not instead of IN while keeping IN for scalar columns" do
      with_transaction_adapter do |adapter|
        create_array_table!(adapter)
        model = build_model(adapter, "compat_pg_arrays")

        special = ['a"b', 'c\\d', "e,f", "{g}", "  spaced  ", "line1\nline2"]
        r1 = model.create!(tags: ["ruby", "postgres"], ratings: [1, 2], grid: [["a", "b"], ["c", "d"]])
        r2 = model.create!(tags: ["postgres", "ruby"], ratings: [3, 4], grid: [["c", "d"], ["a", "b"]])
        r3 = model.create!(tags: [], ratings: [])
        r4 = model.create!(tags: special, ratings: [1, nil])
        r5 = model.create!(tags: ["NULL", nil, "null"])
        r6 = model.create!(tags: nil, ratings: nil)

        eq_relation = model.where(tags: ["ruby", "postgres"])
        expect(eq_relation.to_sql).to end_with('"compat_pg_arrays"."tags" = $1')
        expect(eq_relation.compiled_query.binds).to eq(["{ruby,postgres}"])
        expect(eq_relation.pluck(:id)).to eq([r1.id])

        not_relation = model.where.not(tags: ["ruby", "postgres"])
        expect(not_relation.to_sql).to end_with('"compat_pg_arrays"."tags" != $1')
        expect(not_relation.compiled_query.binds).to eq(["{ruby,postgres}"])
        expect(not_relation.order(:id).pluck(:id)).to eq([r2.id, r3.id, r4.id, r5.id])

        expect(model.where(tags: []).pluck(:id)).to eq([r3.id])
        expect(model.where.not(tags: []).order(:id).pluck(:id)).to eq([r1.id, r2.id, r4.id, r5.id])
        expect(model.where(tags: special).pluck(:id)).to eq([r4.id])
        expect(model.where(tags: ["NULL", nil, "null"]).pluck(:id)).to eq([r5.id])
        expect(model.where(tags: nil).pluck(:id)).to eq([r6.id])
        expect(model.where(grid: [["a", "b"], ["c", "d"]]).pluck(:id)).to eq([r1.id])
        expect(model.where(ratings: ["1", 2]).pluck(:id)).to eq([r1.id])
        expect(model.where(ratings: [1, nil]).pluck(:id)).to eq([r4.id])

        # Scalar primary key column still compiles Array predicates to IN (...)
        scalar_in = model.where(id: [r1.id, r3.id])
        expect(scalar_in.to_sql).to end_with('"compat_pg_arrays"."id" IN ($1, $2)')
        expect(scalar_in.order(:id).pluck(:id)).to eq([r1.id, r3.id])
      end
    end
  end

  # Ported from activerecord/test/cases/adapters/postgresql/json_test.rb & json_shared_test_cases.rb
  describe "PostgreSQL JSON and JSONB edge cases" do
    def create_json_table!(adapter)
      adapter.execute(<<~SQL)
        CREATE TABLE compat_pg_json (
          id bigserial PRIMARY KEY,
          payload jsonb,
          raw_json json,
          objects jsonb[]
        )
      SQL
    end

    it "round-trips deeply nested objects/arrays, unicode, empty collections, special chars, and scalar JSON values" do
      with_transaction_adapter do |adapter|
        create_json_table!(adapter)
        model = build_model(adapter, "compat_pg_json")

        deep = {
          "level1" => {
            "level2" => [
              {"level3" => {"level4" => {"unicode" => "café 日本語 🚀 320×480", "empty_obj" => {}, "empty_arr" => []}}},
              {"quotes" => 'b "a b', '"a"' => "}", '"a\'' => "b", "backslash" => 'c\\d', "newline" => "l1\nl2"}
            ]
          },
          "nested_null" => nil,
          "flags" => [true, false, 0, -42, 1.234, ""]
        }

        record = model.create!(
          payload: deep,
          raw_json: deep,
          objects: [{"foo" => "bar"}, [1, 2, 3], {}, [], ValueRecord::Types::JSON_NULL, nil, "NULL"]
        )
        reloaded = model.find(record.id)

        expect(reloaded.payload).to eql(deep)
        expect(reloaded.raw_json).to eql(deep)
        expect(reloaded.objects).to eql([{"foo" => "bar"}, [1, 2, 3], {}, [], ValueRecord::Types::JSON_NULL, nil, "NULL"])
        expect(reloaded.objects[4]).to equal(ValueRecord::Types::JSON_NULL)
        expect(reloaded.objects[5]).to be_nil
        expect_deeply_frozen(reloaded.payload)
        expect_deeply_frozen(reloaded.raw_json)
        expect_deeply_frozen(reloaded.objects)

        scalar_values = [true, false, 0, 1.234, "str", "", {}, [], ValueRecord::Types::JSON_NULL, nil]
        scalar_values.each do |value|
          row = model.create!(payload: value, raw_json: value)
          loaded = model.find(row.id)
          if value.equal?(ValueRecord::Types::JSON_NULL)
            expect(loaded.payload).to equal(ValueRecord::Types::JSON_NULL)
            expect(loaded.raw_json).to equal(ValueRecord::Types::JSON_NULL)
          elsif value.nil?
            expect(loaded.payload).to be_nil
            expect(loaded.raw_json).to be_nil
          else
            expect(loaded.payload).to eql(value)
            expect(loaded.raw_json).to eql(value)
            expect_deeply_frozen(loaded.payload)
            expect_deeply_frozen(loaded.raw_json)
          end
        end
      end
    end

    it "supports JSONB equality in where, key-order invariance, JSON null vs SQL NULL, and mutation isolation" do
      with_transaction_adapter do |adapter|
        create_json_table!(adapter)
        model = build_model(adapter, "compat_pg_json")

        r_obj = model.create!(payload: {"a" => 1, "b" => 2})
        r_single = model.create!(payload: {"a" => 1})
        r_empty = model.create!(payload: {})
        r_true = model.create!(payload: true)
        r_false = model.create!(payload: false)
        r_zero = model.create!(payload: 0)
        r_str = model.create!(payload: "str")
        r_jnull = model.create!(payload: ValueRecord::Types::JSON_NULL)
        r_snull = model.create!(payload: nil)

        expect(model.where(payload: {"a" => 1}).pluck(:id)).to eq([r_single.id])
        expect(model.where(payload: {a: 1}).pluck(:id)).to eq([r_single.id])
        expect(model.where(payload: {"b" => 2, "a" => 1}).pluck(:id)).to eq([r_obj.id])
        expect(model.where(payload: {}).pluck(:id)).to eq([r_empty.id])
        expect(model.where(payload: true).pluck(:id)).to eq([r_true.id])
        expect(model.where(payload: false).pluck(:id)).to eq([r_false.id])
        expect(model.where(payload: 0).pluck(:id)).to eq([r_zero.id])
        expect(model.where(payload: "str").pluck(:id)).to eq([r_str.id])
        expect(model.where(payload: ValueRecord::Types::JSON_NULL).pluck(:id)).to eq([r_jnull.id])
        expect(model.where(payload: nil).pluck(:id)).to eq([r_snull.id])

        # Reassigning same JSONB with different key order does not mark record dirty
        reloaded_obj = model.find(r_obj.id)
        expect(reloaded_obj.with(payload: {"b" => 2, "a" => 1}).changed?).to be(false)

        # Updating payload from string to nil makes where(payload: nil) match it
        updated_to_nil = model.update!(model.find(r_str.id).with(payload: nil))
        expect(model.where(payload: nil).order(:id).pluck(:id)).to eq([updated_to_nil.id, r_snull.id])

        # Deep freezing and caller mutation isolation
        mutable_str = +"original"
        mutable_arr = [mutable_str]
        caller_hash = {"nested" => mutable_arr}
        isolated = model.create!(payload: caller_hash)

        expect(caller_hash).not_to be_frozen
        expect(mutable_arr).not_to be_frozen
        expect(mutable_str).not_to be_frozen

        mutable_str.replace("mutated")
        mutable_arr << "extra"
        caller_hash["injected"] = true

        expect(isolated.payload).to eql({"nested" => ["original"]})
        expect(model.find(isolated.id).payload).to eql({"nested" => ["original"]})
        expect_deeply_frozen(isolated.payload)
        expect { isolated.payload["nested"] << "nope" }.to raise_error(FrozenError)
        expect { isolated.payload["nested"].first << "nope" }.to raise_error(FrozenError)
      end
    end
  end

  # Ported from activerecord/test/cases/adapters/postgresql/infinity_test.rb & numbers_test.rb
  describe "Infinity, NaN, numeric boundaries, and infinite ranges" do
    def create_numbers_table!(adapter)
      adapter.execute(<<~SQL)
        CREATE TABLE compat_pg_numbers (
          id bigserial PRIMARY KEY,
          small smallint,
          medium integer,
          large bigint,
          single real,
          score double precision,
          amount numeric,
          born date,
          instant timestamptz
        )
      SQL
    end

    it "round-trips Float::INFINITY, -Float::INFINITY, Float::NAN, and special strings on float4/float8 while rejecting them on numeric" do
      with_transaction_adapter do |adapter|
        create_numbers_table!(adapter)
        model = build_model(adapter, "compat_pg_numbers")

        r_pos = model.create!(single: Float::INFINITY, score: Float::INFINITY)
        r_neg = model.create!(single: -Float::INFINITY, score: -Float::INFINITY)
        r_nan = model.create!(single: Float::NAN, score: Float::NAN)

        expect(model.find(r_pos.id).single).to eql(Float::INFINITY)
        expect(model.find(r_pos.id).score).to eql(Float::INFINITY)
        expect(model.find(r_neg.id).single).to eql(-Float::INFINITY)
        expect(model.find(r_neg.id).score).to eql(-Float::INFINITY)
        expect(model.find(r_nan.id).single).to be_nan
        expect(model.find(r_nan.id).score).to be_nan

        # Reassigning Infinity / -Infinity does not mark record dirty (numbers_test.rb)
        expect(model.find(r_pos.id).with(score: Float::INFINITY).changed?).to be(false)
        expect(model.find(r_neg.id).with(score: -Float::INFINITY).changed?).to be(false)

        # String forms "Infinity", "+Infinity", "-Infinity", "NaN" cast & round-trip on float columns (infinity_test.rb)
        s_pos = model.create!(score: "Infinity")
        s_plus = model.create!(score: "+Infinity")
        s_neg = model.create!(score: "-Infinity")
        s_nan = model.create!(score: "NaN")
        expect(model.find(s_pos.id).score).to eql(Float::INFINITY)
        expect(model.find(s_plus.id).score).to eql(Float::INFINITY)
        expect(model.find(s_neg.id).score).to eql(-Float::INFINITY)
        expect(model.find(s_nan.id).score).to be_nan

        # update_all with Float::INFINITY (infinity_test.rb)
        r_update = model.create!(score: 1.5)
        model.where(id: r_update.id).update_all(score: Float::INFINITY)
        expect(model.find(r_update.id).score).to eql(Float::INFINITY)

        # PostgreSQL float8 equality matches NaN = NaN and Infinity = Infinity
        expect(model.where(score: Float::NAN).order(:id).pluck(:id)).to eq([r_nan.id, s_nan.id])
        expect(model.where(score: Float::INFINITY).order(:id).pluck(:id)).to eq([r_pos.id, s_pos.id, s_plus.id, r_update.id])

        # DecimalCodec intentionally rejects non-finite values with CastError
        [Float::INFINITY, -Float::INFINITY, Float::NAN, BigDecimal::INFINITY, -BigDecimal::INFINITY, BigDecimal("NaN"), "Infinity", "-Infinity", "NaN"].each do |invalid|
          expect { model.create!(amount: invalid) }.to raise_error(ValueRecord::Types::CastError, /amount/)
        end
      end
    end

    it "round-trips exact int2, int4, and int8 signed boundaries and raises Types::RangeError on overflow" do
      with_transaction_adapter do |adapter|
        create_numbers_table!(adapter)
        model = build_model(adapter, "compat_pg_numbers")

        mins = model.create!(small: -32_768, medium: -2_147_483_648, large: -9_223_372_036_854_775_808)
        maxs = model.create!(small: 32_767, medium: 2_147_483_647, large: 9_223_372_036_854_775_807)

        reloaded_mins = model.find(mins.id)
        reloaded_maxs = model.find(maxs.id)

        expect([reloaded_mins.small, reloaded_mins.medium, reloaded_mins.large])
          .to eql([-32_768, -2_147_483_648, -9_223_372_036_854_775_808])
        expect([reloaded_maxs.small, reloaded_maxs.medium, reloaded_maxs.large])
          .to eql([32_767, 2_147_483_647, 9_223_372_036_854_775_807])

        {
          small: [-32_769, 32_768],
          medium: [-2_147_483_649, 2_147_483_648],
          large: [-9_223_372_036_854_775_809, 9_223_372_036_854_775_808]
        }.each do |column, out_of_range_values|
          out_of_range_values.each do |value|
            expect { model.create!(column => value) }
              .to raise_error(ValueRecord::Types::RangeError) do |error|
                expect(error.field).to eq(column)
                expect(error.message).not_to include(value.to_s)
              end
          end
        end
      end
    end

    it "preserves high-precision BigDecimal values including negatives, leading/trailing zeros, and large scale" do
      with_transaction_adapter do |adapter|
        create_numbers_table!(adapter)
        model = build_model(adapter, "compat_pg_numbers")

        samples = [
          ["000123.4500", BigDecimal("123.45")],
          ["-0.00000000000000000001", BigDecimal("-1e-20")],
          ["-99999999999999999999999999999999999999.12345678901234567890", BigDecimal("-99999999999999999999999999999999999999.1234567890123456789")],
          ["0.000", BigDecimal(0)],
          ["-0.0", BigDecimal(0)],
          [BigDecimal("1e50"), BigDecimal("1e50")],
          [BigDecimal("-1e-50"), BigDecimal("-1e-50")]
        ]

        samples.each do |input, expected|
          record = model.create!(amount: input)
          reloaded = model.find(record.id)
          expect(reloaded.amount).to be_instance_of(BigDecimal)
          expect(reloaded.amount).to eq(expected)
          expect(reloaded.amount).to be_frozen
        end
      end
    end

    it "compiles and evaluates infinite and open-ended ranges across float, numeric, timestamp, and date columns" do
      with_transaction_adapter do |adapter|
        create_numbers_table!(adapter)
        model = build_model(adapter, "compat_pg_numbers")

        r_low = model.create!(
          score: -5.0,
          amount: BigDecimal("-5.0"),
          born: Date.new(1900, 1, 1),
          instant: Time.utc(2024, 1, 1, 0, 0, 0)
        )
        r_mid = model.create!(
          score: 5.0,
          amount: BigDecimal("5.0"),
          born: Date.new(2024, 2, 29),
          instant: Time.utc(2025, 6, 15, 12, 34, 56, 123456)
        )
        r_high = model.create!(
          score: 25.0,
          amount: BigDecimal("25.0"),
          born: Date.new(2099, 12, 31),
          instant: Time.utc(2026, 1, 1, 0, 0, 0)
        )
        r_inf = model.create!(score: Float::INFINITY)
        r_ninf = model.create!(score: -Float::INFINITY)

        # Float column infinite ranges
        expect(model.where(score: 1.0..Float::INFINITY).order(:id).pluck(:id)).to eq([r_mid.id, r_high.id, r_inf.id])
        expect(model.where(score: -Float::INFINITY..10.0).order(:id).pluck(:id)).to eq([r_low.id, r_mid.id, r_ninf.id])
        expect(model.where(score: -Float::INFINITY...5.0).order(:id).pluck(:id)).to eq([r_low.id, r_ninf.id])
        expect(model.where(score: -Float::INFINITY..Float::INFINITY).order(:id).pluck(:id)).to eq([r_low.id, r_mid.id, r_high.id, r_inf.id, r_ninf.id])
        expect(model.where(score: Float::INFINITY..10.0).pluck(:id)).to eq([])
        expect(model.where(score: 1.0..-Float::INFINITY).pluck(:id)).to eq([])
        expect(model.where.not(score: 1.0..Float::INFINITY).order(:id).pluck(:id)).to eq([r_low.id, r_ninf.id])

        # Numeric column infinite ranges
        expect(model.where(amount: BigDecimal("1.0")..Float::INFINITY).order(:id).pluck(:id)).to eq([r_mid.id, r_high.id])
        expect(model.where(amount: -Float::INFINITY..BigDecimal("10.0")).order(:id).pluck(:id)).to eq([r_low.id, r_mid.id])
        expect(model.where(amount: -Float::INFINITY..Float::INFINITY).count).to eq(5)

        # Timestamp column infinite and open-ended ranges (excludes NULL rows r_inf/r_ninf)
        expect(model.where(instant: -Float::INFINITY..Float::INFINITY).count).to eq(3)
        expect(model.where(instant: nil..nil).count).to eq(5)
        expect(model.where(instant: Time.utc(2025, 1, 1)..).order(:id).pluck(:id)).to eq([r_mid.id, r_high.id])
        expect(model.where(instant: ..Time.utc(2025, 6, 15, 12, 34, 56, 123456)).order(:id).pluck(:id)).to eq([r_low.id, r_mid.id])
        expect(model.where(instant: ...Time.utc(2025, 6, 15, 12, 34, 56, 123456)).order(:id).pluck(:id)).to eq([r_low.id])

        # Date column infinite and open-ended ranges (excludes NULL rows r_inf/r_ninf)
        expect(model.where(born: -Float::INFINITY..Float::INFINITY).count).to eq(3)
        expect(model.where(born: nil..nil).count).to eq(5)
        expect(model.where(born: Date.new(2024, 2, 29)..).order(:id).pluck(:id)).to eq([r_mid.id, r_high.id])
        expect(model.where(born: ..Date.new(2024, 2, 29)).order(:id).pluck(:id)).to eq([r_low.id, r_mid.id])
        expect(model.where(born: Date.new(2024, 2, 29)..Date::Infinity.new).order(:id).pluck(:id)).to eq([r_mid.id, r_high.id])
      end
    end
  end

  # Ported from activerecord/test/cases/adapters/postgresql/timestamp_test.rb & uuid_test.rb
  describe "Timestamps, dates, and UUIDs" do
    it "preserves microsecond precision on timestamptz and timestamp and normalizes non-UTC inputs and session zones to UTC" do
      with_transaction_adapter(time_zone: "America/Jamaica") do |adapter|
        adapter.execute(<<~SQL)
          CREATE TABLE compat_pg_times (
            id bigserial PRIMARY KEY,
            instant timestamptz,
            wall_time timestamp,
            born date
          )
        SQL
        model = build_model(adapter, "compat_pg_times")

        exact_utc = Time.utc(2025, 6, 15, 12, 34, 56, 123456)
        non_utc = Time.new(2025, 6, 15, 18, 4, 56 + Rational(123456, 1_000_000), "+05:30")
        expect(non_utc.utc_offset).to eq(19_800)

        record = model.create!(instant: non_utc, wall_time: non_utc)
        reloaded = model.find(record.id)

        expect(reloaded.instant).to eql(exact_utc).and be_utc.and be_frozen
        expect(reloaded.instant.usec).to eq(123_456)
        expect(reloaded.wall_time).to eql(exact_utc).and be_utc.and be_frozen
        expect(reloaded.wall_time.usec).to eq(123_456)

        # Raw SQL insert with explicit offset (mirrors timestamp_test.rb:14)
        adapter.execute("INSERT INTO compat_pg_times (instant) VALUES ('2010-01-01 10:00:00-1')")
        loaded = model.where(instant: Time.utc(2010, 1, 1, 11, 0, 0)).take!
        expect(loaded.instant).to eql(Time.utc(2010, 1, 1, 11, 0, 0)).and be_utc.and be_frozen

        # Pre-1970 negative epoch microseconds do not lose precision
        pre_epoch = Time.utc(1969, 12, 31, 23, 59, 59, 123456)
        old_record = model.create!(instant: pre_epoch, wall_time: pre_epoch)
        expect(model.find(old_record.id).instant).to eql(pre_epoch).and be_utc
        expect(model.find(old_record.id).wall_time).to eql(pre_epoch).and be_utc
      end
    end

    it "deserializes historical PostgreSQL timestamptz values with sub-minute LMT offsets (±HH:MM:SS)" do
      with_transaction_adapter(time_zone: "Europe/Paris") do |adapter|
        adapter.execute(<<~SQL)
          CREATE TABLE compat_pg_lmt_times (
            id bigserial PRIMARY KEY,
            instant timestamptz
          )
        SQL
        model = build_model(adapter, "compat_pg_lmt_times")

        # In Europe/Paris, 1900-01-01 uses Paris Mean Time (+00:09:21)
        t1900 = Time.utc(1900, 1, 1, 0, 0, 0, 123456)
        record = model.create!(instant: t1900)
        reloaded = model.find(record.id)
        expect(reloaded.instant).to eql(t1900).and be_utc.and be_frozen

        # In America/New_York, 1880-01-01 uses LMT (-04:56:02)
        adapter.execute("SET LOCAL TIME ZONE 'America/New_York'")
        t1880 = Time.utc(1880, 1, 1, 12, 0, 0, 654321)
        record_ny = model.create!(instant: t1880)
        reloaded_ny = model.find(record_ny.id)
        expect(reloaded_ny.instant).to eql(t1880).and be_utc.and be_frozen

        # Invalid calendar dates and malformed sub-minute offsets are still rejected
        [
          "1900-02-29T00:00:00Z",
          "2025-01-01T00:00:00+02:00:61",
          "2025-01-01T00:00:00+0200:30"
        ].each do |invalid_ts|
          expect { model.create!(instant: invalid_ts) }.to raise_error(ValueRecord::Types::CastError, /instant/)
        end
      end
    end

    it "round-trips dates across leap years and early/late centuries and rejects impossible dates" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TABLE compat_pg_dates (
            id bigserial PRIMARY KEY,
            born date
          )
        SQL
        model = build_model(adapter, "compat_pg_dates")

        dates = [
          Date.new(1900, 1, 1),
          Date.new(1900, 2, 28),
          Date.new(2000, 2, 29),
          Date.new(2024, 2, 29),
          Date.new(2099, 12, 31)
        ]

        dates.each do |expected|
          record = model.create!(born: expected)
          reloaded = model.find(record.id)
          expect(reloaded.born).to eql(expected).and be_frozen
        end

        ["1900-02-29", "2023-02-29", "2025-02-30", "not-a-date", ""].each do |bad_date|
          expect { model.create!(born: bad_date) }.to raise_error(ValueRecord::Types::CastError, /born/)
        end
      end
    end

    it "handles UUID normalization, strict format validation, and full UUID primary key CRUD and queries" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TABLE compat_pg_uuids (
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            guid uuid,
            label text
          )
        SQL
        model = build_model(adapter, "compat_pg_uuids")

        # Database-generated UUID primary key via gen_random_uuid()
        generated = model.create!(label: "auto")
        expect(generated.id).to match(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/)
        expect(generated.id).to be_frozen

        # Explicit lowercase, uppercase, and non-RFC-4122 hex UUIDs normalize to lowercase UTF-8
        lower = "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"
        upper = "B1EEBC99-9C0B-4EF8-FB6D-6BB9BD380A22"
        explicit = model.create!(id: upper, guid: lower.upcase, label: "explicit")
        expect(explicit.id).to eq(upper.downcase).and be_frozen
        expect(explicit.guid).to eq(lower).and be_frozen

        # find, multi-ID find, where(id: [...]), pluck, update!, and delete!
        expect(model.find(upper)).to eq(explicit)
        expect(model.find(upper.downcase)).to eq(explicit)
        expect(model.find(generated.id, upper).map(&:id)).to match_array([generated.id, explicit.id])

        missing_uuid = "00000000-0000-0000-0000-000000000000"
        expect { model.find(missing_uuid) }.to raise_error(ValueRecord::RecordNotFound)

        where_ids = model.where(id: [generated.id, upper]).order(:label).pluck(:id, :label)
        expect(where_ids).to eq([[generated.id, "auto"], [explicit.id, "explicit"]])

        # Reassigning same UUID in different case does not mark dirty or violate primary key immutability
        same_pk = explicit.with(id: upper, guid: lower.upcase)
        expect(same_pk.changed?).to be(false)

        updated = model.update!(explicit.with(label: "renamed"))
        expect(model.find(explicit.id).label).to eq("renamed")

        # Hyphenless, braced, non-hex, blank, and non-string UUIDs are strictly rejected
        invalid_uuids = [
          lower.delete("-"),
          "{#{lower}}",
          "z0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
          "foobar",
          "",
          123_456,
          [lower]
        ]
        invalid_uuids.each do |bad_uuid|
          expect { model.create!(guid: bad_uuid) }.to raise_error(ValueRecord::Types::CastError, /guid/)
        end
        expect { model.find(123_456) }.to raise_error(ValueRecord::Types::CastError, /id/)

        model.delete!(updated)
        expect(model.pluck(:id)).to eq([generated.id])
      end
    end
  end
end
