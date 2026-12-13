# frozen_string_literal: true

require "bigdecimal"
require "date"
require "spec_helper"
require "support/test_database"
require "time"
require "value_record"

RSpec.describe "Types & Codecs P1 hardening" do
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

  def build_model(adapter, table, &block)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = table
    klass.adapter = adapter
    klass.class_eval(&block) if block
    klass
  end

  describe "1. Round-trip serialization of decoded PostgreSQL special values" do
    describe "DecimalCodec" do
      it "round-trips decoded NaN, Infinity, and -Infinity through cast, serialize, and deserialize" do
        codec = ValueRecord::Types.default_registry.resolve!(:numeric)

        decoded_nan = codec.deserialize("NaN")
        decoded_pos_inf = codec.deserialize("Infinity")
        decoded_neg_inf = codec.deserialize("-Infinity")

        expect(decoded_nan).to be_instance_of(BigDecimal).and be_nan.and be_frozen
        expect(decoded_pos_inf).to be_instance_of(BigDecimal).and eq(BigDecimal::INFINITY).and be_frozen
        expect(decoded_neg_inf).to be_instance_of(BigDecimal).and eq(-BigDecimal::INFINITY).and be_frozen

        expect(codec.cast(decoded_nan)).to equal(decoded_nan)
        expect(codec.cast(decoded_pos_inf)).to equal(decoded_pos_inf)
        expect(codec.cast(decoded_neg_inf)).to equal(decoded_neg_inf)

        expect(codec.serialize(decoded_nan)).to eq("NaN")
        expect(codec.serialize(decoded_pos_inf)).to eq("Infinity")
        expect(codec.serialize(decoded_neg_inf)).to eq("-Infinity")

        expect(codec.deserialize(decoded_nan)).to equal(decoded_nan)
        expect(codec.deserialize(decoded_pos_inf)).to equal(decoded_pos_inf)
        expect(codec.deserialize(decoded_neg_inf)).to equal(decoded_neg_inf)
      end

      it "round-trips decoded special numerics through where, update!, and numeric[] in PostgreSQL 17" do
        with_transaction_adapter do |adapter, conn|
          conn.exec(<<~SQL)
            CREATE TABLE special_decimals_p1 (
              id serial PRIMARY KEY,
              label text NOT NULL,
              amount numeric,
              amounts numeric[]
            );
            INSERT INTO special_decimals_p1 (label, amount, amounts) VALUES
              ('nan', 'NaN'::numeric, '{NaN,Infinity,-Infinity}'::numeric[]),
              ('pos_inf', 'Infinity'::numeric, '{Infinity,1.5}'::numeric[]),
              ('neg_inf', '-Infinity'::numeric, '{-Infinity,-2.5}'::numeric[]);
          SQL

          model = build_model(adapter, "special_decimals_p1")
          nan_row = model.find_by!(label: "nan")
          pos_row = model.find_by!(label: "pos_inf")
          neg_row = model.find_by!(label: "neg_inf")

          expect(model.where(amount: nan_row.amount).pluck(:id)).to eq([nan_row.id])
          expect(model.where(amount: pos_row.amount).pluck(:id)).to eq([pos_row.id])
          expect(model.where(amount: neg_row.amount).pluck(:id)).to eq([neg_row.id])

          updated_nan = model.update!(nan_row.with(label: "nan_updated"))
          expect(updated_nan.label).to eq("nan_updated")
          expect(updated_nan.amount).to be_nan

          swapped = model.update!(pos_row.with(amount: neg_row.amount, amounts: nan_row.amounts))
          reloaded = model.find(swapped.id)
          expect(reloaded.amount).to eq(-BigDecimal::INFINITY)
          expect(reloaded.amounts[0]).to be_nan
          expect(reloaded.amounts[1]).to eq(BigDecimal::INFINITY)
          expect(reloaded.amounts[2]).to eq(-BigDecimal::INFINITY)
        end
      end
    end

    describe "DateCodec" do
      it "round-trips infinity, -infinity, Date::Infinity, BC dates, and extended AD dates through cast and serialize" do
        codec = ValueRecord::Types.default_registry.resolve!(:date)

        pos_inf = codec.deserialize("infinity")
        neg_inf = codec.deserialize("-infinity")
        ides_bc = codec.deserialize("0044-03-15 BC")
        year_1_bc = codec.deserialize("0001-01-01 BC")
        min_pg_bc = codec.deserialize("4713-01-01 BC")
        year_10000 = codec.deserialize("10000-01-01")

        expect(pos_inf).to eql(Float::INFINITY)
        expect(neg_inf).to eql(-Float::INFINITY)
        expect(ides_bc).to eql(Date.new(-43, 3, 15, Date::GREGORIAN)).and be_frozen
        expect(year_1_bc).to eql(Date.new(0, 1, 1, Date::GREGORIAN)).and be_frozen
        expect(min_pg_bc).to eql(Date.new(-4712, 1, 1, Date::GREGORIAN)).and be_frozen
        expect(year_10000).to eql(Date.new(10_000, 1, 1, Date::GREGORIAN)).and be_frozen

        expect(codec.cast(pos_inf)).to eql(Float::INFINITY)
        expect(codec.cast(neg_inf)).to eql(-Float::INFINITY)
        expect(codec.cast(Date::Infinity.new(1))).to eql(Float::INFINITY)
        expect(codec.cast(Date::Infinity.new(-1))).to eql(-Float::INFINITY)
        expect(codec.cast(ides_bc)).to eql(ides_bc).and be_frozen
        expect(codec.cast(year_1_bc)).to eql(year_1_bc).and be_frozen
        expect(codec.cast(min_pg_bc)).to eql(min_pg_bc).and be_frozen
        expect(codec.cast(year_10000)).to eql(year_10000).and be_frozen

        expect(codec.serialize(pos_inf)).to eq("infinity")
        expect(codec.serialize(neg_inf)).to eq("-infinity")
        expect(codec.serialize(Date::Infinity.new(1))).to eq("infinity")
        expect(codec.serialize(Date::Infinity.new(-1))).to eq("-infinity")
        expect(codec.serialize(ides_bc)).to eq("0044-03-15 BC")
        expect(codec.serialize(year_1_bc)).to eq("0001-01-01 BC")
        expect(codec.serialize(min_pg_bc)).to eq("4713-01-01 BC")
        expect(codec.serialize(year_10000)).to eq("10000-01-01")

        # Non-infinite floats, NaN, Date::Infinity(0), and out-of-PG-range dates still raise CastError
        [Float::NAN, 1.5, Date::Infinity.new(0), Date.new(-4713, 12, 31, Date::GREGORIAN), Date.new(5_874_898, 1, 1, Date::GREGORIAN)].each do |invalid|
          expect { codec.cast(invalid, field: :born) }.to raise_error(ValueRecord::Types::CastError, /born/)
        end
      end

      it "round-trips decoded infinity, -infinity, and BC dates through where, create!, and update! in PostgreSQL 17" do
        with_transaction_adapter do |adapter, conn|
          conn.exec(<<~SQL)
            CREATE TABLE special_dates_p1 (
              id serial PRIMARY KEY,
              label text NOT NULL,
              happened_on date
            );
            INSERT INTO special_dates_p1 (label, happened_on) VALUES
              ('pos_inf', 'infinity'::date),
              ('neg_inf', '-infinity'::date),
              ('bc_44', '0044-03-15 BC'::date),
              ('bc_1', '0001-01-01 BC'::date);
          SQL

          model = build_model(adapter, "special_dates_p1")
          pos_row = model.find_by!(label: "pos_inf")
          neg_row = model.find_by!(label: "neg_inf")
          bc44_row = model.find_by!(label: "bc_44")
          bc1_row = model.find_by!(label: "bc_1")

          expect(model.where(happened_on: pos_row.happened_on).pluck(:id)).to eq([pos_row.id])
          expect(model.where(happened_on: neg_row.happened_on).pluck(:id)).to eq([neg_row.id])
          expect(model.where(happened_on: bc44_row.happened_on).pluck(:id)).to eq([bc44_row.id])
          expect(model.where(happened_on: bc1_row.happened_on).pluck(:id)).to eq([bc1_row.id])

          updated_bc = model.update!(bc44_row.with(label: "ides_of_march", happened_on: bc44_row.happened_on))
          expect(model.find(updated_bc.id).happened_on).to eql(Date.new(-43, 3, 15, Date::GREGORIAN))
          expect(conn.exec_params("SELECT happened_on::text FROM special_dates_p1 WHERE id = $1", [updated_bc.id]).getvalue(0, 0)).to eq("0044-03-15 BC")

          created_inf = model.create!(label: "created_inf", happened_on: Float::INFINITY)
          expect(model.find(created_inf.id).happened_on).to eql(Float::INFINITY)

          updated_neg = model.update!(created_inf.with(happened_on: -Float::INFINITY))
          expect(model.find(updated_neg.id).happened_on).to eql(-Float::INFINITY)
        end
      end
    end

    describe "TimestampTzCodec" do
      it "round-trips infinity, -infinity, BC timestamps, and extended AD timestamps through cast and serialize" do
        tz_codec = ValueRecord::Types.default_registry.resolve!(:timestamptz)
        ts_codec = ValueRecord::Types.default_registry.resolve!(:timestamp)

        pos_inf = tz_codec.deserialize("infinity")
        neg_inf = tz_codec.deserialize("-infinity")
        bc_ts = tz_codec.deserialize("0044-03-15 12:00:00.123456+00 BC")
        year_1_bc = tz_codec.deserialize("0001-01-01 00:00:00+00 BC")
        year_10000 = tz_codec.deserialize("10000-01-01 00:00:00+00")

        expect(pos_inf).to eql(Float::INFINITY)
        expect(neg_inf).to eql(-Float::INFINITY)
        expect(bc_ts).to eql(Time.utc(-43, 3, 15, 12, 0, 0, 123_456)).and be_frozen
        expect(year_1_bc).to eql(Time.utc(0, 1, 1, 0, 0, 0)).and be_frozen
        expect(year_10000).to eql(Time.utc(10_000, 1, 1, 0, 0, 0)).and be_frozen

        [tz_codec, ts_codec].each do |codec|
          expect(codec.cast(pos_inf)).to eql(Float::INFINITY)
          expect(codec.cast(neg_inf)).to eql(-Float::INFINITY)
          expect(codec.cast(bc_ts)).to eql(bc_ts).and be_utc.and be_frozen
          expect(codec.cast(year_1_bc)).to eql(year_1_bc).and be_utc.and be_frozen
          expect(codec.cast(year_10000)).to eql(year_10000).and be_utc.and be_frozen

          expect(codec.serialize(pos_inf)).to eq("infinity")
          expect(codec.serialize(neg_inf)).to eq("-infinity")
          expect(codec.serialize(bc_ts)).to eq("0044-03-15 12:00:00.123456+00 BC")
          expect(codec.serialize(year_1_bc)).to eq("0001-01-01 00:00:00.000000+00 BC")
          expect(codec.serialize(year_10000)).to eq("10000-01-01T00:00:00.000000Z")

          [Float::NAN, 1.5, Time.utc(-4713, 12, 31), Time.utc(294_277, 1, 1)].each do |invalid|
            expect { codec.cast(invalid, field: :instant) }.to raise_error(ValueRecord::Types::CastError, /instant/)
          end
        end
      end

      it "round-trips decoded infinity, -infinity, and BC timestamps through where, create!, and update! in PostgreSQL 17" do
        with_transaction_adapter(time_zone: "America/New_York") do |adapter, conn|
          conn.exec(<<~SQL)
            CREATE TABLE special_timestamps_p1 (
              id serial PRIMARY KEY,
              label text NOT NULL,
              instant timestamptz,
              wall_time timestamp
            );
            INSERT INTO special_timestamps_p1 (label, instant, wall_time) VALUES
              ('pos_inf', 'infinity'::timestamptz, 'infinity'::timestamp),
              ('neg_inf', '-infinity'::timestamptz, '-infinity'::timestamp),
              ('bc_44', '0044-03-15 12:00:00.123456+00 BC'::timestamptz, '0044-03-15 12:00:00.123456 BC'::timestamp);
          SQL

          model = build_model(adapter, "special_timestamps_p1")
          pos_row = model.find_by!(label: "pos_inf")
          neg_row = model.find_by!(label: "neg_inf")
          bc_row = model.find_by!(label: "bc_44")

          expect(model.where(instant: pos_row.instant).pluck(:id)).to eq([pos_row.id])
          expect(model.where(instant: neg_row.instant).pluck(:id)).to eq([neg_row.id])
          expect(model.where(instant: bc_row.instant).pluck(:id)).to eq([bc_row.id])
          expect(model.where(wall_time: bc_row.wall_time).pluck(:id)).to eq([bc_row.id])

          updated_bc = model.update!(bc_row.with(label: "bc_updated", instant: bc_row.instant, wall_time: bc_row.wall_time))
          reloaded_bc = model.find(updated_bc.id)
          expect(reloaded_bc.instant).to eql(Time.utc(-43, 3, 15, 12, 0, 0, 123_456)).and be_utc
          expect(reloaded_bc.wall_time).to eql(Time.utc(-43, 3, 15, 12, 0, 0, 123_456)).and be_utc

          created_inf = model.create!(label: "created_inf", instant: Float::INFINITY, wall_time: -Float::INFINITY)
          reloaded_inf = model.find(created_inf.id)
          expect(reloaded_inf.instant).to eql(Float::INFINITY)
          expect(reloaded_inf.wall_time).to eql(-Float::INFINITY)
        end
      end
    end
  end

  describe "2. Subnanosecond truncation in TimestampTzCodec#cast" do
    it "truncates subnanosecond fractions on UTC fast path to match serialized microsecond precision" do
      codec = ValueRecord::Types.default_registry.resolve!(:timestamptz)

      subnano_pos = Time.at(Rational(1, 10**10)).utc
      subnano_neg = Time.at(Rational(-1, 10**10)).utc
      subnano_with_usec = Time.utc(2025, 6, 15, 12, 34, 56, Rational(123_456_000_1, 10_000))

      expect(subnano_pos.nsec).to eq(0)
      expect(subnano_pos.subsec).to eq(Rational(1, 10**10))

      [subnano_pos, subnano_neg, subnano_with_usec].each do |input|
        casted = codec.cast(input)
        round_tripped = codec.deserialize(codec.serialize(input))

        expect(casted).to eql(round_tripped).and be_utc.and be_frozen
        expect((casted.subsec * 1_000_000).denominator).to eq(1)
        expect(casted).not_to equal(input)
      end

      exact_utc = Time.utc(2025, 6, 15, 12, 34, 56, 123_456).freeze
      expect(codec.cast(exact_utc)).to equal(exact_utc)
    end

    it "finds records by array of timestamptz primary keys even when given subnanosecond Time objects" do
      with_transaction_adapter do |adapter, conn|
        conn.exec("CREATE TABLE ts_pk_subnano (id timestamptz PRIMARY KEY, label text NOT NULL)")
        model = build_model(adapter, "ts_pk_subnano")

        subnano = Time.at(Rational(1, 10**10)).utc
        created = model.create!(id: subnano, label: "epoch")

        expect(created.id).to eql(Time.utc(1970, 1, 1, 0, 0, 0))
        expect(created.id.subsec).to eq(0)
        expect(model.find([subnano]).map(&:label)).to eq(["epoch"])
        expect(model.find(subnano).label).to eq("epoch")
      end
    end
  end

  describe "3. PostgreSQL json/jsonb numbers outside IEEE-754 float64 range" do
    it "preserves out-of-float64-range numbers as frozen BigDecimal while keeping Integer and Float types and rejecting non-finite Ruby values" do
      json_codec = ValueRecord::Types.default_registry.resolve!(:json)
      jsonb_codec = ValueRecord::Types.default_registry.resolve!(:jsonb)

      [json_codec, jsonb_codec].each do |codec|
        pos_overflow = codec.deserialize("1e400")
        neg_overflow = codec.deserialize("-1e400")
        mid_overflow = codec.deserialize("3.1622776601683795e309")
        underflow = codec.deserialize("1e-400")
        neg_underflow = codec.deserialize("-1e-400")

        expect(pos_overflow).to be_instance_of(BigDecimal).and eq(BigDecimal("1e400")).and be_frozen
        expect(neg_overflow).to be_instance_of(BigDecimal).and eq(BigDecimal("-1e400")).and be_frozen
        expect(mid_overflow).to be_instance_of(BigDecimal).and eq(BigDecimal("3.1622776601683795e309")).and be_frozen
        expect(underflow).to be_instance_of(BigDecimal).and eq(BigDecimal("1e-400")).and be_frozen
        expect(neg_underflow).to be_instance_of(BigDecimal).and eq(BigDecimal("-1e-400")).and be_frozen

        expect(codec.serialize(pos_overflow)).to eq("1e400")
        expect(codec.serialize(neg_overflow)).to eq("-1e400")
        expect(codec.serialize(underflow)).to eq("1e-400")

        nested = codec.deserialize('{"int":42,"flt":1.25,"big":1e400,"neg":-1e400,"list":[1e309,2,0.5]}')
        expect(nested.fetch("int")).to be_instance_of(Integer).and eq(42)
        expect(nested.fetch("flt")).to be_instance_of(Float).and eq(1.25)
        expect(nested.fetch("big")).to be_instance_of(BigDecimal).and eq(BigDecimal("1e400")).and be_frozen
        expect(nested.fetch("neg")).to be_instance_of(BigDecimal).and eq(BigDecimal("-1e400")).and be_frozen
        expect(nested.fetch("list")[0]).to be_instance_of(BigDecimal).and eq(BigDecimal("1e309")).and be_frozen
        expect(nested.fetch("list")[1]).to be_instance_of(Integer).and eq(2)
        expect(nested.fetch("list")[2]).to be_instance_of(Float).and eq(0.5)
        expect(nested).to be_frozen

        [Float::INFINITY, -Float::INFINITY, Float::NAN, BigDecimal::INFINITY, -BigDecimal::INFINITY, BigDecimal("NaN")].each do |non_finite|
          expect { codec.cast(non_finite, field: :payload) }.to raise_error(ValueRecord::Types::CastError, /payload/)
          expect { codec.serialize(non_finite, field: :payload) }.to raise_error(ValueRecord::Types::CastError, /payload/)
        end
      end
    end

    it "hydrates, plucks, and round-trips extreme json and jsonb numbers in PostgreSQL 17" do
      with_transaction_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE TABLE extreme_json_p1 (
            id serial PRIMARY KEY,
            doc jsonb,
            raw_doc json
          );
          INSERT INTO extreme_json_p1 (doc, raw_doc) VALUES
            ('{"pos": 1e400, "neg": -1e400, "mid": 3.16227766e309, "tiny": 1e-400, "i": 7, "f": 1.5}'::jsonb,
             '{"pos": 1e400, "neg": -1e400, "mid": 3.16227766e309, "tiny": 1e-400, "i": 7, "f": 1.5}'::json);
        SQL

        model = build_model(adapter, "extreme_json_p1")
        row = model.first!

        # jsonb normalizes exact integer exponents (1e400 -> 10**400) while json preserves raw scientific notation.
        expect(row.doc.fetch("pos")).to be_instance_of(Integer).and eq(10**400)
        expect(row.doc.fetch("neg")).to be_instance_of(Integer).and eq(-(10**400))
        expect(row.doc.fetch("mid")).to eq(BigDecimal("3.16227766e309"))
        expect(row.doc.fetch("tiny")).to be_instance_of(BigDecimal).and eq(BigDecimal("1e-400")).and be_frozen
        expect(row.doc.fetch("i")).to be_instance_of(Integer).and eq(7)
        expect(row.doc.fetch("f")).to be_instance_of(Float).and eq(1.5)

        expect(row.raw_doc.fetch("pos")).to be_instance_of(BigDecimal).and eq(BigDecimal("1e400")).and be_frozen
        expect(row.raw_doc.fetch("neg")).to be_instance_of(BigDecimal).and eq(BigDecimal("-1e400")).and be_frozen
        expect(row.raw_doc.fetch("mid")).to be_instance_of(BigDecimal).and eq(BigDecimal("3.16227766e309")).and be_frozen
        expect(row.raw_doc.fetch("tiny")).to be_instance_of(BigDecimal).and eq(BigDecimal("1e-400")).and be_frozen
        expect(row.raw_doc.fetch("i")).to be_instance_of(Integer).and eq(7)
        expect(row.raw_doc.fetch("f")).to be_instance_of(Float).and eq(1.5)

        plucked_doc, plucked_raw = model.pluck(:doc, :raw_doc).first
        expect(plucked_doc.fetch("pos")).to eq(10**400)
        expect(plucked_raw.fetch("neg")).to eq(BigDecimal("-1e400"))

        created = model.create!(
          doc: {"huge" => BigDecimal("1e400"), "tiny" => BigDecimal("1e-400")},
          raw_doc: {"huge" => BigDecimal("-1e400")}
        )
        reloaded = model.find(created.id)
        expect(reloaded.doc.fetch("huge")).to eq(BigDecimal("1e400"))
        expect(reloaded.doc.fetch("tiny")).to eql(BigDecimal("1e-400")).and be_frozen
        expect(reloaded.raw_doc).to eql({"huge" => BigDecimal("-1e400")})
        expect(model.where(doc: {"huge" => BigDecimal("1e400"), "tiny" => BigDecimal("1e-400")}).pluck(:id)).to eq([created.id])
      end
    end
  end

  describe "4. Types.prepare_bind unboundable? check before serialize for AttributeTypeOverrideCodec" do
    def build_bounded_raising_codec
      Class.new do
        def type_name
          :bounded_int
        end

        def cast(value)
          return nil if value.nil?

          Integer(value)
        end

        def unboundable?(value)
          return false unless value.is_a?(Integer)
          return 1 if value > 100
          return -1 if value < 0

          false
        end

        def serialize(value)
          casted = cast(value)
          raise ::RangeError, "out of range" if unboundable?(casted)

          casted&.to_s
        end

        def deserialize(value)
          value.nil? ? nil : Integer(value)
        end
      end.new.freeze
    end

    def build_bounded_nil_serializing_codec
      Class.new do
        def type_name
          :bounded_nil_int
        end

        def cast(value)
          return nil if value.nil?

          Integer(value)
        end

        def unboundable?(value)
          return false unless value.is_a?(Integer)
          return 1 if value > 100
          return -1 if value < 0

          false
        end

        def serialize(value)
          casted = cast(value)
          return nil if unboundable?(casted)

          casted&.to_s
        end

        def deserialize(value)
          value.nil? ? nil : Integer(value)
        end
      end.new.freeze
    end

    it "checks unboundable? before calling serialize in Types.prepare_bind so out-of-range values compile to 1=0 instead of crashing or emitting IS NULL" do
      with_transaction_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE TABLE bounded_items_p1 (
            id serial PRIMARY KEY,
            score integer
          );
          INSERT INTO bounded_items_p1 (score) VALUES (10), (50), (NULL);
        SQL

        raising_codec = build_bounded_raising_codec
        nil_codec = build_bounded_nil_serializing_codec

        raising_model = build_model(adapter, "bounded_items_p1") { attribute_types(score: raising_codec) }
        nil_model = build_model(adapter, "bounded_items_p1") { attribute_types(score: nil_codec) }

        # Out-of-range Integer and String inputs both compile to WHERE 1=0 without invoking serialize
        [999, "999", -5, "-5"].each do |out_of_range|
          rel_raising = raising_model.where(score: out_of_range)
          expect(rel_raising.to_sql).to end_with("WHERE 1=0")
          expect(rel_raising.compiled_query.binds).to eq([])
          expect(rel_raising.to_a).to eq([])

          # Critical: nil-returning serialize must NOT compile to WHERE score IS NULL and match the NULL row!
          rel_nil = nil_model.where(score: out_of_range)
          expect(rel_nil.to_sql).to end_with("WHERE 1=0")
          expect(rel_nil.compiled_query.binds).to eq([])
          expect(rel_nil.to_a).to eq([])
        end

        # IN arrays filter out unboundable values cleanly; all-unboundable IN compiles to 1=0
        expect(raising_model.where(score: [10, 999]).pluck(:score)).to eq([10])
        expect(raising_model.where(score: [999, -5]).to_sql).to end_with("WHERE 1=0")
        expect(nil_model.where(score: [999]).to_a).to eq([])

        # Ranges with out-of-range bounds compile cleanly without calling serialize
        expect(raising_model.where(score: 200..300).to_sql).to end_with("WHERE 1=0")
        expect(raising_model.where(score: 200..300).to_a).to eq([])

        # Valid values and explicit nil still work normally
        expect(raising_model.where(score: 50).pluck(:score)).to eq([50])
        expect(nil_model.where(score: nil).pluck(:score)).to eq([nil])

        # Matches type_registry behavior on the exact same codec
        custom_registry = ValueRecord::Types.default_registry.with(type_name: "int4", oid: 23, codec: raising_codec)
        registry_model = build_model(adapter, "bounded_items_p1")
        registry_model.type_registry = custom_registry
        expect(raising_model.where(score: 999).to_sql).to eq(registry_model.where(score: 999).to_sql)
        expect(raising_model.where(score: "999").to_sql).to eq(registry_model.where(score: "999").to_sql)

        # Direct write with out-of-range value still raises RangeError during serialization
        expect { raising_model.create!(score: 999) }.to raise_error(::RangeError)
      end
    end
  end
end
