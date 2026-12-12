# frozen_string_literal: true

require "open3"
require "spec_helper"
require "value_record/types"

RSpec.describe ValueRecord::Types::Registry do
  subject(:registry) { ValueRecord::Types.default_registry }

  def expect_invalid(codec, *values)
    values.each do |value|
      %i[cast serialize deserialize].each do |operation|
        expect { codec.public_send(operation, value, field: :payload) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error).to have_attributes(field: :payload, type_name: codec.type_name, cause: nil)
          expect(error.message).to include("payload", codec.type_name.to_s)
          expect(error.full_message).not_to include("secret-token-xyz")
        end
      end
    end
  end

  it "reports unsupported names and OIDs unless optional lookup was requested" do
    %w[point xml tsvector].each do |name|
      expect(registry.resolve_or_nil(name)).to be_nil
      expect { registry.resolve!(name) }.to raise_error(ValueRecord::Types::UnknownTypeError, /#{name}/) do |error|
        expect(error).to have_attributes(type_name: name, oid: nil)
      end
    end
    expect(registry.resolve_or_nil(oid: 999999)).to be_nil
    expect { registry.resolve!(999999) }.to raise_error(ValueRecord::Types::UnknownTypeError, /999999/)
    column = Struct.new(:type_name, :oid).new("point", 600)
    expect { registry.for_column(column) }.to raise_error(ValueRecord::Types::UnknownTypeError, /point.*600/) do |error|
      expect(error).to have_attributes(type_name: "point", oid: 600)
    end
  end

  it "extends a frozen singleton without modifying existing registrations" do
    expect(registry).to equal(ValueRecord::Types.default_registry)
    expect(registry).to be_frozen
    codec = registry.resolve!(:integer)
    extended = registry.with(type_name: "counter", oid: 999999, codec:)
    expect(extended).to be_frozen
    expect(extended.resolve!("counter")).to equal(codec)
    expect(extended.resolve!(oid: 999999)).to equal(codec)
    expect(extended.register(type_name: "other", codec:).resolve!(:other)).to equal(codec)
    expect(extended.resolve!(:int4)).to equal(codec)
    expect(registry.resolve_or_nil(:counter)).to be_nil
    expect(registry.resolve_or_nil(999999)).to be_nil
  end

  describe "integers" do
    {smallint: ["int2", 21, 16], integer: ["int4", 23, 32], bigint: ["int8", 20, 64]}.each do |name, (pg_name, oid, bits)|
      it "resolves #{name} and accepts both signed #{bits}-bit limits" do
        codec = registry.resolve!(name)
        expect(codec).to be_frozen
        expect(codec.type_name).to eq(name)
        expect(registry.resolve!(type_name: pg_name)).to equal(codec)
        expect(registry.resolve!(oid)).to equal(codec)
        limit = 2**(bits - 1)
        [-limit, limit - 1].each do |value|
          expect(codec.cast(value.to_s)).to eql(value)
          expect(codec.serialize(value)).to eq(value.to_s)
          expect(codec.deserialize(value)).to eql(value)
          expect(codec.deserialize(value.to_s)).to eql(value)
        end
      end

      it "rejects #{name} overflow without disclosing the value" do
        limit = 2**(bits - 1)
        [-limit - 1, limit].each do |value|
          %i[cast serialize deserialize].each do |operation|
            expect { registry.resolve!(name).public_send(operation, value.to_s, field: :quota) }
              .to raise_error(ValueRecord::Types::RangeError) do |error|
                expect(error.message).to include("quota", name.to_s)
                expect(error.message).not_to include(value.to_s)
              end
          end
        end
      end
    end

    it "accepts only integers and complete signed base-ten strings" do
      codec = registry.resolve!(:int4)
      expect(codec.cast("+0042")).to eql(42)
      expect_invalid(codec, "secret-token-xyz", "42abc", "12.5", "1_000", " 7", "", true, false, 4.0)
    end
  end

  describe "decimal" do
    let(:codec) { registry.resolve!(:numeric) }

    it "preserves all 38 digits through construction, binds and results" do
      number = "1234567890123456789012345678.1234567891"
      expected = BigDecimal(number)
      expect(codec.cast(number)).to eql(expected).and be_frozen
      expect(codec.serialize(expected)).to eq(number)
      expect(codec.deserialize(number)).to eql(expected)
      expect(codec.serialize("-1e-4")).to eq("-0.0001")
    end

    it "accepts integers, finite floats and exactly representable fractions" do
      expect(codec.cast(10**60)).to eql(BigDecimal("1e60"))
      expect(codec.cast(0.1)).to eql(BigDecimal("0.1"))
      expect(codec.cast(1r / 8)).to eql(BigDecimal("0.125"))
      expect(codec.cast(1r / (2**128)).to_r).to eq(1r / (2**128))
    end

    it "rejects lossy, non-finite and malformed decimals on cast/serialize while deserializing PostgreSQL special numerics" do
      expect_invalid(codec, 1r / 3, Float::INFINITY, BigDecimal("NaN"), "secret-token-xyz", "", "1_2", "1.2x", false)
      ["Infinity", "-Infinity", "NaN"].each do |special|
        expect { codec.cast(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
        expect { codec.serialize(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
      end
      expect(codec.deserialize("NaN")).to be_a(BigDecimal).and be_nan
      expect(codec.deserialize("Infinity")).to eq(BigDecimal::INFINITY)
      expect(codec.deserialize("-Infinity")).to eq(-BigDecimal::INFINITY)
    end

    it "checks PostgreSQL numeric limits before expanding an exponent into a bind" do
      expect(codec.cast("1e131071")).to eql(BigDecimal("1e131071"))
      expect(codec.cast("1e-16383")).to eql(BigDecimal("1e-16383"))
      expect_invalid(codec, "1e131072", BigDecimal("1e-16384"))
    end
  end

  describe "float" do
    let(:codec) { registry.resolve!(:float8) }

    it "converts numeric values and complete decimal strings to floats" do
      expect(codec.cast(42)).to eql(42.0)
      expect(codec.cast(BigDecimal("123.456"))).to eql(123.456)
      expect(codec.serialize("1.25e1")).to eq("12.5")
      expect(codec.deserialize("-0.5")).to eql(-0.5)
      expect(codec.deserialize(0.5)).to eql(0.5)
      expect_invalid(codec, "secret-token-xyz", "0x12", "3_5", "5.5s", "", true)
    end

    it "reads PostgreSQL special values as text or decoded floats" do
      expect(codec.deserialize("Infinity")).to eql(Float::INFINITY)
      expect(codec.deserialize("-Infinity")).to eql(-Float::INFINITY)
      expect(codec.deserialize("NaN")).to be_nan
      expect(codec.deserialize(Float::NAN)).to be_nan
      expect(codec.serialize(-Float::INFINITY)).to eq("-Infinity")
    end
  end

  describe "text" do
    let(:codec) { registry.resolve!(:text) }

    it "preserves empty and Unicode strings without freezing the caller's string" do
      input = +"café 東京"
      value = codec.cast(input)
      input.clear
      expect(value).to eq("café 東京").and be_frozen
      expect(codec.serialize("")).to eq("")
      expect(codec.deserialize("")).to eq("").and be_frozen
      expect(codec.cast("ascii".encode("US-ASCII")).encoding).to eq(Encoding::UTF_8)
    end

    it "rejects invalid bytes, embedded zeroes and implicit conversions" do
      expect_invalid(codec, "secret-token-xyz\xFF", "secret-token-xyz\0", :symbol, true, [], {})
    end
  end

  describe "boolean" do
    let(:codec) { registry.resolve!(:bool) }

    it "distinguishes false from NULL and decodes both PostgreSQL representations" do
      {true => "t", false => "f"}.each do |value, bind|
        expect(codec.cast(value)).to be(value)
        expect(codec.serialize(value)).to eq(bind)
        expect(codec.deserialize(value)).to be(value)
        expect(codec.deserialize(bind)).to be(value)
      end
      expect(codec.deserialize(nil)).to be_nil
    end

    it "accepts PostgreSQL text only when reading results" do
      expect { codec.cast("t") }.to raise_error(ValueRecord::Types::CastError)
      expect { codec.serialize("f") }.to raise_error(ValueRecord::Types::CastError)
      expect_invalid(codec, "secret-token-xyz", "", "true", "false", 0, 1, 2)
    end
  end

  describe "date" do
    let(:codec) { registry.resolve!(:date) }

    it "validates leap days and preserves dates before 1970" do
      date = Date.new(1960, 2, 29)
      expect(codec.cast(date)).to eql(date).and be_frozen
      expect(date).not_to be_frozen
      expect(codec.serialize(date)).to eq("1960-02-29")
      expect(codec.deserialize("2024-02-29")).to eql(Date.new(2024, 2, 29))
    end

    it "rejects malformed dates, implicit time conversions, and infinity on cast/serialize while deserializing PostgreSQL infinity" do
      expect_invalid(codec, "secret-token-xyz", "", "2025-02-30", "20240229",
        DateTime.new(2025), Time.utc(2025))
      ["infinity", "-infinity"].each do |special|
        expect { codec.cast(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
        expect { codec.serialize(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
      end
      expect(codec.deserialize("infinity")).to eq(Float::INFINITY)
      expect(codec.deserialize("-infinity")).to eq(-Float::INFINITY)
    end
  end

  describe "timestamp with time zone" do
    let(:codec) { registry.resolve!(:timestamptz) }

    it "truncates Time and DateTime to UTC microseconds without changing the input" do
      input = Time.iso8601("2025-03-09T07:30:00.123456789+05:30")
      expected = Time.utc(2025, 3, 9, 2, 0, 0, 123456)
      [input, input.to_datetime].each do |value|
        expect(codec.cast(value)).to eql(expected).and be_utc.and be_frozen
        expect(codec.serialize(value)).to eq("2025-03-09T02:00:00.123456Z")
      end
      expect(input.utc_offset).to eq(19800)
      expect(input.nsec).to eq(123456789)
      expect(input).not_to be_frozen
    end

    it "uses explicit offsets for skipped and repeated hours across daylight saving changes" do
      expect(codec.deserialize("2025-03-09 02:30:00-05")).to eql(Time.utc(2025, 3, 9, 7, 30))
      expect(codec.cast("2025-11-02T01:30:00-04:00")).to eql(Time.utc(2025, 11, 2, 5, 30))
      expect(codec.cast("2025-11-02T01:30:00-05:00")).to eql(Time.utc(2025, 11, 2, 6, 30))
      expect(codec.serialize("2025-01-01 01:00:00.1+02")).to eq("2024-12-31T23:00:00.100000Z")
      expect(codec.serialize("2025-01-01T00:00:00Z")).to eq("2025-01-01T00:00:00.000000Z")
    end

    it "rejects missing offsets, impossible dates, invalid times, and infinity on cast/serialize while deserializing PostgreSQL infinity" do
      expect_invalid(codec, "secret-token-xyz", "", "2025-03-09 02:30:00",
        "2025-02-30T12:00:00Z", "2025-01-01T25:00:00Z", "2025-01-01T00:00:00+02:61", Date.new(2025))
      ["infinity", "-infinity"].each do |special|
        expect { codec.cast(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
        expect { codec.serialize(special, field: :payload) }.to raise_error(ValueRecord::Types::CastError)
      end
      expect(codec.deserialize("infinity")).to eq(Float::INFINITY)
      expect(codec.deserialize("-infinity")).to eq(-Float::INFINITY)
    end

    it "treats PostgreSQL timestamps without a time zone as UTC" do
      timestamp = registry.resolve!("timestamp without time zone")
      expect(timestamp.deserialize("1969-12-31 23:59:59.999999")).to eql(Time.utc(1969, 12, 31, 23, 59, 59, 999999)).and be_utc
      expect(timestamp.serialize("2024-02-29T01:00:00")).to eq("2024-02-29T01:00:00.000000Z")
    end
  end

  describe "UUID" do
    let(:codec) { registry.resolve!(:uuid) }
    let(:uuid) { "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11" }

    it "normalizes either case to a frozen lowercase UTF-8 string" do
      input = uuid.upcase.b
      expect(codec.cast(input)).to eq(uuid).and be_frozen
      expect(codec.cast(input).encoding).to eq(Encoding::UTF_8)
      expect(codec.serialize(input)).to eq(uuid)
      expect(codec.deserialize(uuid)).to eq(uuid).and be_frozen
      expect(input).to eq(uuid.upcase)
    end

    it "rejects non-hex digits, missing hyphens, braces and blank input" do
      expect_invalid(codec, "secret-token-xyz", "", uuid.sub("a", "g"), uuid.chop, uuid.delete("-"), "{#{uuid}}", [uuid])
    end
  end

  it "shares a frozen codec across each set of names and OIDs" do
    {
      decimal: ["numeric", 1700],
      float: ["float4", "real", "float8", "double precision", 700, 701],
      text: ["varchar", "bpchar", "char", "name", "citext", 25, 1043, 1042, 18, 19],
      boolean: ["bool", 16],
      date: [1082],
      timestamptz: ["timestamp with time zone", 1184],
      timestamp: ["timestamp without time zone", 1114],
      uuid: [2950]
    }.each do |name, aliases|
      codec = registry.resolve!(name)
      expect(codec).to be_frozen
      expect(codec.type_name).to eq(name)
      aliases.each { |key| expect(registry.resolve!(key)).to equal(codec) }
    end
  end

  it "preserves NULL across all operations and types" do
    %i[smallint integer bigint decimal float text boolean date timestamptz timestamp uuid].each do |name|
      codec = registry.resolve!(name)
      expect(codec.cast(nil)).to be_nil
      expect(codec.serialize(nil)).to be_nil
      expect(codec.deserialize(nil)).to be_nil
    end
  end

  it "loads the codec entry point without Rails or the PostgreSQL driver", :isolation do
    _, stderr, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-rvalue_record/types", "-e", <<~RUBY)
      abort "Loaded a database driver or framework" if defined?(PG) || defined?(ActiveRecord) ||
        defined?(ActiveModel) || defined?(ActiveSupport) || defined?(Rails) || defined?(Sequel)
    RUBY
    expect(status).to be_success, stderr
  end
end
