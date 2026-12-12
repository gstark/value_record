# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/record"
require "value_record/schema"
require "value_record/types"

RSpec.describe "JSON and Array codecs" do
  describe ValueRecord::Types::JsonCodec do
    it "exposes a frozen JSON_NULL sentinel distinct from nil and empty collections" do
      sentinel = ValueRecord::Types::JSON_NULL

      expect(sentinel).to be_frozen
      expect(sentinel).to be_json_null
      expect(sentinel).not_to be_nil
      expect(sentinel.inspect).to eq("ValueRecord::Types::JSON_NULL")
      expect(sentinel).not_to eq(nil)
      expect(sentinel).not_to eq({})
      expect(sentinel).not_to eq([])
      expect(sentinel).to eql(ValueRecord::Types::JSON_NULL)
    end

    it "distinguishes SQL NULL, JSON null, empty objects, and empty arrays across all operations" do
      codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      sentinel = ValueRecord::Types::JSON_NULL

      expect(codec).to be_frozen
      expect(codec.type_name).to eq(:jsonb)

      expect(codec.cast(nil)).to be_nil
      expect(codec.serialize(nil)).to be_nil
      expect(codec.deserialize(nil)).to be_nil

      expect(codec.cast(sentinel)).to equal(sentinel)
      expect(codec.serialize(sentinel)).to eq("null")
      expect(codec.deserialize("null")).to equal(sentinel)
      expect(codec.deserialize(" null ")).to equal(sentinel)
      expect(codec.deserialize(sentinel)).to equal(sentinel)

      expect(codec.cast({})).to eql({}).and be_frozen
      expect(codec.serialize({})).to eq("{}")
      expect(codec.deserialize("{}")).to eql({}).and be_frozen

      expect(codec.cast([])).to eql([]).and be_frozen
      expect(codec.serialize([])).to eq("[]")
      expect(codec.deserialize("[]")).to eql([]).and be_frozen
    end

    it "round-trips nested structures, primitives, Unicode, quotes, escapes, and nested nulls" do
      codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      nested = {
        "greeting" => "café 日本語 🚀",
        "quotes" => %(b "a" 'c' \\d),
        "braces" => "{a,b}",
        "count" => 42,
        "ratio" => 1.25,
        "active" => true,
        "archived" => false,
        "empty" => nil,
        "items" => [1, nil, {"nested" => [true, "ok", {}]}, []]
      }

      encoded = codec.serialize(nested)
      decoded = codec.deserialize(encoded)
      expect(decoded).to eql(nested)
      expect(decoded).to be_frozen
      expect(decoded.fetch("greeting")).to be_frozen
      expect(decoded.fetch("items")).to be_frozen
      expect(decoded.fetch("items")[2]).to be_frozen
      expect(decoded.fetch("items")[2].fetch("nested")).to be_frozen
      expect(decoded.fetch("items")[2].fetch("nested")[1]).to be_frozen

      expect(codec.deserialize('{"key": null}')).to eql({"key" => nil})
      expect(codec.deserialize("[null]")).to eql([nil])
      expect(codec.cast({"key" => ValueRecord::Types::JSON_NULL})).to eql({"key" => nil})
      expect(codec.serialize({"key" => ValueRecord::Types::JSON_NULL})).to eq('{"key":null}')

      [42, -7, 1.5, true, false, "hello", ""].each do |primitive|
        serialized = codec.serialize(primitive)
        deserialized = codec.deserialize(serialized)
        expect(deserialized).to eql(primitive)
        expect(deserialized).to be_frozen
      end
    end

    it "normalizes Symbol keys to String keys and rejects colliding keys" do
      codec = ValueRecord::Types::JsonCodec.new(:jsonb)

      cast_value = codec.cast({user: {first_name: "Ada", tags: ["admin"]}})
      expect(cast_value).to eql({"user" => {"first_name" => "Ada", "tags" => ["admin"]}})
      expect(cast_value).to be_frozen
      expect(cast_value.fetch("user")).to be_frozen

      expect { codec.cast({:a => 1, "a" => 2}, field: :payload) }.to raise_error(ValueRecord::Types::CastError) do |error|
        expect(error).to have_attributes(field: :payload, type_name: :jsonb, cause: nil)
      end
    end

    it "rejects non-JSON values, non-finite floats, invalid encodings, jsonb NUL bytes, and malformed JSON without leaking values" do
      jsonb_codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      json_codec = ValueRecord::Types::JsonCodec.new(:json)

      invalid_ruby_values = [
        Time.utc(2025, 1, 1),
        Object.new,
        :secret_symbol,
        Float::NAN,
        Float::INFINITY,
        -Float::INFINITY,
        {1 => "secret-token-xyz"},
        {nil => "secret-token-xyz"},
        {"nested" => Time.utc(2025, 1, 1)},
        ["secret-token-xyz", Float::NAN],
        "secret-token-xyz\xFF".b,
        {"secret-token-xyz\xFF".b => 1}
      ]

      invalid_ruby_values.each do |value|
        %i[cast serialize deserialize].each do |operation|
          expect { jsonb_codec.public_send(operation, value, field: :metadata) }
            .to raise_error(ValueRecord::Types::CastError) do |error|
              expect(error).to have_attributes(field: :metadata, type_name: :jsonb, cause: nil)
              expect(error.message).to include("metadata", "jsonb")
              expect(error.full_message).not_to include("secret-token-xyz", "secret_symbol")
            end
        end
      end

      ["secret-token-xyz\0", {"k" => "secret-token-xyz\0"}, {"secret-token-xyz\0" => 1}].each do |nul_value|
        %i[cast serialize].each do |operation|
          expect { jsonb_codec.public_send(operation, nul_value, field: :metadata) }
            .to raise_error(ValueRecord::Types::CastError) do |error|
              expect(error).to have_attributes(field: :metadata, type_name: :jsonb, cause: nil)
              expect(error.full_message).not_to include("secret-token-xyz")
            end
        end
      end
      expect { jsonb_codec.deserialize('{"k":"secret-token-xyz\\u0000"}', field: :metadata) }
        .to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error).to have_attributes(field: :metadata, type_name: :jsonb, cause: nil)
          expect(error.full_message).not_to include("secret-token-xyz")
        end

      ["", "{broken-secret-token-xyz", "secret-token-xyz", "NaN", "Infinity", '{"a":}'].each do |malformed|
        expect { json_codec.deserialize(malformed, field: :payload) }
          .to raise_error(ValueRecord::Types::CastError) do |error|
            expect(error).to have_attributes(field: :payload, type_name: :json, cause: nil)
            expect(error.message).to include("payload", "json")
            expect(error.full_message).not_to include("secret-token-xyz", "broken")
          end
      end
    end

    it "deep-freezes copies without freezing caller inputs and rejects cyclic structures" do
      codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      inner_text = +"original"
      inner_list = [inner_text]
      input = {"list" => inner_list}

      cast_value = codec.cast(input)
      expect(input).not_to be_frozen
      expect(inner_list).not_to be_frozen
      expect(inner_text).not_to be_frozen

      inner_text.replace("mutated")
      inner_list << "extra"
      input["added"] = true

      expect(cast_value).to eql({"list" => ["original"]})
      expect(cast_value).to be_frozen
      expect(cast_value.fetch("list")).to be_frozen
      expect(cast_value.fetch("list").first).to be_frozen

      shared = {"x" => 1}
      expect(codec.cast([shared, shared])).to eql([{"x" => 1}, {"x" => 1}])

      cyclic_hash = {}
      cyclic_hash["self"] = cyclic_hash
      expect { codec.cast(cyclic_hash, field: :payload) }.to raise_error(ValueRecord::CyclicValueError)
      expect { codec.serialize(cyclic_hash, field: :payload) }.to raise_error(ValueRecord::CyclicValueError)

      cyclic_array = []
      cyclic_array << cyclic_array
      expect { codec.cast(cyclic_array, field: :payload) }.to raise_error(ValueRecord::CyclicValueError)
      expect { codec.serialize(cyclic_array, field: :payload) }.to raise_error(ValueRecord::CyclicValueError)
    end
  end

  describe ValueRecord::Types::ArrayCodec do
    it "distinguishes SQL NULL, empty arrays, NULL elements, literal NULL strings, and empty strings" do
      text_codec = ValueRecord::Types::TextCodec.new(:text)
      codec = ValueRecord::Types::ArrayCodec.new(element_codec: text_codec, type_name: :_text)

      expect(codec).to be_frozen
      expect(codec.type_name).to eq(:_text)
      expect(codec.element_codec).to equal(text_codec)

      expect(codec.cast(nil)).to be_nil
      expect(codec.serialize(nil)).to be_nil
      expect(codec.deserialize(nil)).to be_nil

      expect(codec.cast([])).to eql([]).and be_frozen
      expect(codec.serialize([])).to eq("{}")
      expect(codec.deserialize("{}")).to eql([]).and be_frozen
      expect(codec.deserialize(" { } ")).to eql([]).and be_frozen

      mixed = [nil, "NULL", "null", ""]
      expect(codec.serialize(mixed)).to eq('{NULL,"NULL","null",""}')
      decoded = codec.deserialize('{NULL,"NULL","null",""}')
      expect(decoded).to eql(mixed)
      expect(decoded).to be_frozen
      expect(decoded[1]).to be_frozen
      expect(decoded[3]).to be_frozen

      expect(codec.deserialize("{null,Null,NULL}")).to eql([nil, nil, nil])
      expect(codec.deserialize('{\NULL,hello world}')).to eql(["NULL", "hello world"])
    end

    it "round-trips special characters, quotes, backslashes, delimiters, whitespace, and Unicode" do
      codec = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::TextCodec.new(:text),
        type_name: :_text
      )

      special = [
        "",
        "one{",
        "two}",
        'three"',
        "four\\",
        "five ",
        "six\t",
        "seven\n",
        "eight,",
        "nine",
        "ten\r",
        "    ",
        "NULL",
        "null",
        "{",
        "}",
        'some "s that need to be escaped"',
        'foo\\",bar,baz,\\',
        "val3_with_'_multiple_quote_'_chars",
        "café",
        "nový",
        "ファイル",
        "日本語 🚀",
        nil
      ]

      serialized = codec.serialize(special)
      expect(codec.deserialize(serialized)).to eql(special)
      expect(codec.serialize(["plain", "a,b", "a b", ""])).to eq('{plain,"a,b","a b",""}')
    end

    it "handles multidimensional rectangular arrays and whitespace around unquoted elements" do
      int_codec = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::IntegerCodec.new(:integer, bits: 32),
        type_name: :_int4
      )
      text_codec = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::TextCodec.new(:text),
        type_name: :_text
      )

      matrix = [[1, 2], [3, nil]]
      expect(int_codec.serialize(matrix)).to eq("{{1,2},{3,NULL}}")
      decoded_matrix = int_codec.deserialize("{{1,2},{3,NULL}}")
      expect(decoded_matrix).to eql(matrix)
      expect(decoded_matrix).to be_frozen
      expect(decoded_matrix).to all(be_frozen)

      expect(int_codec.deserialize(" { 1 , 2 , NULL } ")).to eql([1, 2, nil])

      cube = [[["1", "2"], ["", "4"], ["    ", "5"]]]
      expect(text_codec.deserialize(text_codec.serialize(cube))).to eql(cube)
    end

    it "coerces typed elements across scalar and JSONB element codecs" do
      registry = ValueRecord::Types.default_registry

      int4 = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:int4), type_name: :_int4)
      expect(int4.cast(["1", 2, nil])).to eql([1, 2, nil]).and be_frozen
      expect(int4.serialize(["1", 2, nil])).to eq("{1,2,NULL}")
      expect(int4.deserialize("{1,2,NULL}")).to eql([1, 2, nil])

      int8 = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:int8), type_name: :_int8)
      expect(int8.deserialize("{-9223372036854775808,9223372036854775807}")).to eql([-9223372036854775808, 9223372036854775807])

      bool = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:bool), type_name: :_bool)
      expect(bool.serialize([true, false, nil])).to eq("{t,f,NULL}")
      expect(bool.deserialize("{t,f,NULL}")).to eql([true, false, nil])
      expect(bool.deserialize(["t", "f", nil])).to eql([true, false, nil])

      uuid = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:uuid), type_name: :_uuid)
      raw_uuid = "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11"
      expect(uuid.cast([raw_uuid, nil])).to eql([raw_uuid.downcase, nil])
      expect(uuid.deserialize("{#{raw_uuid},NULL}")).to eql([raw_uuid.downcase, nil])

      numeric = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:numeric), type_name: :_numeric)
      expect(numeric.deserialize("{12.34,-0.5,NULL}")).to eql([BigDecimal("12.34"), BigDecimal("-0.5"), nil])

      date = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:date), type_name: :_date)
      expect(date.deserialize("{2024-02-29,NULL}")).to eql([Date.new(2024, 2, 29), nil])

      tz = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:timestamptz), type_name: :_timestamptz)
      ts_input = "2025-03-09T07:30:00.123456+05:30"
      ts_expected = Time.utc(2025, 3, 9, 2, 0, 0, 123456)
      expect(tz.deserialize(tz.serialize([ts_input, nil]))).to eql([ts_expected, nil])

      jsonb = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::JsonCodec.new(:jsonb),
        type_name: :_jsonb
      )
      docs = [{a: 1}, [1, 2, 3], [4], ValueRecord::Types::JSON_NULL, nil, "hello", 42]
      expected_docs = [{"a" => 1}, [1, 2, 3], [4], ValueRecord::Types::JSON_NULL, nil, "hello", 42]
      serialized_docs = jsonb.serialize(docs)
      decoded_docs = jsonb.deserialize(serialized_docs)
      expect(decoded_docs).to eql(expected_docs)
      expect(decoded_docs).to be_frozen
      expect(decoded_docs[0]).to be_frozen
      expect(decoded_docs[1]).to be_frozen
    end

    it "rejects invalid elements, ragged dimensions, and malformed syntax without leaking values" do
      registry = ValueRecord::Types.default_registry
      int4 = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:int4), type_name: :_int4)
      text = ValueRecord::Types::ArrayCodec.new(element_codec: registry.resolve!(:text), type_name: :_text)

      ["secret-token-xyz", 123, {}, true].each do |non_array|
        %i[cast serialize].each do |operation|
          expect { int4.public_send(operation, non_array, field: :scores) }
            .to raise_error(ValueRecord::Types::CastError) do |error|
              expect(error).to have_attributes(field: :scores, type_name: :_int4, cause: nil)
              expect(error.message).to include("scores", "_int4")
              expect(error.full_message).not_to include("secret-token-xyz")
            end
        end
      end

      [
        ["secret-token-xyz"],
        [[1], [2, 3]],
        [1, [2]],
        [[1], nil],
        [nil, [1]],
        [[]],
        [[], []]
      ].each do |invalid_array|
        %i[cast serialize deserialize].each do |operation|
          expect { int4.public_send(operation, invalid_array, field: :scores) }
            .to raise_error(ValueRecord::Types::CastError) do |error|
              expect(error).to have_attributes(field: :scores, type_name: :_int4, cause: nil)
              expect(error.message).to include("scores", "_int4")
              expect(error.full_message).not_to include("secret-token-xyz")
            end
        end
      end

      expect { int4.cast([2_147_483_648], field: :scores) }.to raise_error(ValueRecord::Types::RangeError) do |error|
        expect(error).to have_attributes(field: :scores, type_name: :_int4, cause: nil)
        expect(error.full_message).not_to include("2147483648")
      end

      [
        "",
        "secret-token-xyz",
        "{secret-token-xyz\xFF}".b,
        "1,2",
        "{1,2",
        "1,2}",
        "{1,,2}",
        "{1,}",
        "{,1}",
        '{"unterminated-secret-token-xyz}',
        '{"a"b}',
        "{1,2}extra",
        "{{1},{2,3}}",
        "{{1},{}}",
        "{{1},NULL}",
        '{"bad\\',
        "{a\"b}",
        "{a{b}"
      ].each do |malformed|
        expect { text.deserialize(malformed, field: :tags) }
          .to raise_error(ValueRecord::Types::CastError) do |error|
            expect(error).to have_attributes(field: :tags, type_name: :_text, cause: nil)
            expect(error.message).to include("tags", "_text")
            expect(error.full_message).not_to include("secret-token-xyz")
          end
      end
    end

    it "deep-freezes copies without freezing caller inputs and rejects cyclic arrays" do
      text = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::TextCodec.new(:text),
        type_name: :_text
      )

      item = +"alpha"
      row = [item]
      input = [row]

      cast_value = text.cast(input)
      expect(input).not_to be_frozen
      expect(row).not_to be_frozen
      expect(item).not_to be_frozen

      item.replace("changed")
      row << "beta"
      input << ["gamma"]

      expect(cast_value).to eql([["alpha"]])
      expect(cast_value).to be_frozen
      expect(cast_value.first).to be_frozen
      expect(cast_value.first.first).to be_frozen

      shared_row = ["x", "y"]
      expect(text.cast([shared_row, shared_row])).to eql([["x", "y"], ["x", "y"]])

      cyclic = []
      cyclic << cyclic
      expect { text.cast(cyclic, field: :tags) }.to raise_error(ValueRecord::CyclicValueError)
      expect { text.serialize(cyclic, field: :tags) }.to raise_error(ValueRecord::CyclicValueError)

      jsonb_array = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::JsonCodec.new(:jsonb),
        type_name: :_jsonb
      )
      cyclic_doc = {}
      cyclic_doc["self"] = cyclic_doc
      expect { jsonb_array.cast([cyclic_doc], field: :docs) }.to raise_error(ValueRecord::CyclicValueError)
      expect { jsonb_array.cast(cyclic, field: :docs) }.to raise_error(ValueRecord::CyclicValueError)
    end
  end

  describe "Registry resolution for JSON and array types" do
    it "resolves json, jsonb, and standard PostgreSQL array types by name and OID" do
      registry = ValueRecord::Types.default_registry

      {
        json: [114, ValueRecord::Types::JsonCodec],
        jsonb: [3802, ValueRecord::Types::JsonCodec]
      }.each do |name, (oid, klass)|
        codec = registry.resolve!(name)
        expect(codec).to be_instance_of(klass).and be_frozen
        expect(codec.type_name).to eq(name)
        expect(registry.resolve!(oid)).to equal(codec)
        expect(registry.resolve!(type_name: name.to_s, oid:)).to equal(codec)
      end

      {
        _bool: [1000, :boolean],
        _int2: [1005, :smallint],
        _int4: [1007, :integer],
        _int8: [1016, :bigint],
        _text: [1009, :text],
        _varchar: [1015, :text],
        _bpchar: [1014, :text],
        _float4: [1021, :float],
        _float8: [1022, :float],
        _numeric: [1231, :decimal],
        _date: [1182, :date],
        _timestamp: [1115, :timestamp],
        _timestamptz: [1185, :timestamptz],
        _uuid: [2951, :uuid],
        _json: [199, :json],
        _jsonb: [3807, :jsonb]
      }.each do |name, (oid, element_type_name)|
        codec = registry.resolve!(name)
        expect(codec).to be_instance_of(ValueRecord::Types::ArrayCodec).and be_frozen
        expect(codec.type_name).to eq(name)
        expect(codec.element_codec.type_name).to eq(element_type_name)
        expect(registry.resolve!(oid)).to equal(codec)
        expect(registry.resolve!(type_name: name.to_s)).to equal(codec)
      end
    end

    it "dynamically resolves _<registered_type> arrays while rejecting unknown or nested array names" do
      registry = ValueRecord::Types.default_registry
      extended = registry.with(type_name: "counter", oid: 999_999, codec: registry.resolve!(:int4))

      dynamic_codec = extended.resolve_or_nil("_counter")
      expect(dynamic_codec).to be_instance_of(ValueRecord::Types::ArrayCodec).and be_frozen
      expect(dynamic_codec.type_name).to eq(:_counter)
      expect(dynamic_codec.element_codec).to equal(registry.resolve!(:int4))
      expect(dynamic_codec.deserialize("{1,2,NULL}")).to eql([1, 2, nil])
      expect(extended.resolve!(:_counter).element_codec).to equal(registry.resolve!(:int4))

      alias_array = registry.resolve!(:_integer)
      expect(alias_array).to be_instance_of(ValueRecord::Types::ArrayCodec).and be_frozen
      expect(alias_array.element_codec).to equal(registry.resolve!(:integer))

      %w[_point _unknown __int4 _].each do |unknown|
        expect(registry.resolve_or_nil(unknown)).to be_nil
        expect { registry.resolve!(unknown) }.to raise_error(ValueRecord::Types::UnknownTypeError, /#{Regexp.escape(unknown)}/)
      end
    end
  end

  describe "PostgreSQL 17 live JSON and array round trips" do
    before(:context) { TestSupport::TestDatabase.ensure_database! }

    def with_pg_table
      connection = TestSupport::TestDatabase.connect
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      adapter.execute("SET LOCAL TIME ZONE 'America/New_York'")
      adapter.execute(<<~SQL)
        CREATE TABLE json_array_samples (
          doc jsonb,
          raw_json json,
          tags text[],
          scores integer[],
          grid text[][],
          ids uuid[],
          docs jsonb[],
          flags boolean[],
          amounts numeric(10, 2)[],
          days date[],
          instants timestamptz[]
        )
      SQL
      columns = ValueRecord::Schema::Introspector.new(adapter).inspect_table("json_array_samples").columns
      yield adapter, columns
    ensure
      connection&.exec("ROLLBACK")
      connection&.close
    end

    def round_trip(adapter, columns, registry, **inputs)
      binds = columns.map do |column|
        registry.for_column(column).serialize(inputs[column.name], field: column.name)
      end
      placeholders = (1..binds.size).map { |position| "$#{position}" }.join(", ")
      result = adapter.execute("INSERT INTO json_array_samples VALUES (#{placeholders}) RETURNING *", binds)
      columns.zip(result.rows.fetch(0)).to_h do |column, value|
        [column.name, registry.for_column(column).deserialize(value, field: column.name)]
      end
    end

    it "round-trips nested JSONB/JSON, JSON null vs SQL NULL, empty collections, and typed arrays" do
      registry = ValueRecord::Types.default_registry

      with_pg_table do |adapter, columns|
        uuid1 = "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"
        uuid2 = "b1eebc99-9c0b-4ef8-bb6d-6bb9bd380a22"
        instant = Time.utc(2025, 3, 9, 2, 0, 0, 123456)

        nested_doc = {
          "user" => {"name" => "Ada", "roles" => ["admin", "ops"]},
          "empty_obj" => {},
          "empty_arr" => [],
          "missing" => nil,
          "unicode" => "日本語 🚀",
          "quoted" => %(a "b" \\c)
        }
        special_tags = [
          "a,b",
          'quote " here',
          "back\\slash",
          "{braces}",
          "NULL",
          "null",
          nil,
          "",
          "日本語 🚀",
          "val'with'quotes",
          'foo\\",bar,baz,\\',
          "  spaces  "
        ]
        grid = [["a,1", "NULL"], [nil, "日本語 🚀"]]
        docs = [{"k" => 1}, [1, 2, 3], [4], ValueRecord::Types::JSON_NULL, nil, "text"]

        row = round_trip(
          adapter,
          columns,
          registry,
          doc: nested_doc,
          raw_json: {"ordered" => [1, nil, true]},
          tags: special_tags,
          scores: [1, nil, -42, 0],
          grid:,
          ids: [uuid1.upcase, nil, uuid2],
          docs:,
          flags: [true, false, nil],
          amounts: [BigDecimal("12.50"), nil, BigDecimal("-0.25")],
          days: [Date.new(2024, 2, 29), nil],
          instants: ["2025-03-09T07:30:00.123456+05:30", nil]
        )

        expect(row.fetch(:doc)).to eql(nested_doc).and be_frozen
        expect(row.fetch(:doc).fetch("user")).to be_frozen
        expect(row.fetch(:raw_json)).to eql({"ordered" => [1, nil, true]}).and be_frozen
        expect(row.fetch(:tags)).to eql(special_tags).and be_frozen
        expect(row.fetch(:tags).first).to be_frozen
        expect(row.fetch(:scores)).to eql([1, nil, -42, 0]).and be_frozen
        expect(row.fetch(:grid)).to eql(grid).and be_frozen
        expect(row.fetch(:grid).first).to be_frozen
        expect(row.fetch(:ids)).to eql([uuid1, nil, uuid2]).and be_frozen
        expect(row.fetch(:docs)).to eql(docs).and be_frozen
        expect(row.fetch(:docs).first).to be_frozen
        expect(row.fetch(:docs)[3]).to equal(ValueRecord::Types::JSON_NULL)
        expect(row.fetch(:docs)[4]).to be_nil
        expect(row.fetch(:flags)).to eql([true, false, nil]).and be_frozen
        expect(row.fetch(:amounts)).to eql([BigDecimal("12.50"), nil, BigDecimal("-0.25")]).and be_frozen
        expect(row.fetch(:days)).to eql([Date.new(2024, 2, 29), nil]).and be_frozen
        expect(row.fetch(:instants)).to eql([instant, nil]).and be_frozen
      end
    end

    it "distinguishes SQL NULL, JSON null, empty JSON objects, empty JSON arrays, and empty PG arrays in PostgreSQL" do
      registry = ValueRecord::Types.default_registry

      with_pg_table do |adapter, columns|
        sql_null_row = round_trip(adapter, columns, registry, doc: nil, raw_json: nil, tags: nil, scores: nil)
        expect(sql_null_row.fetch(:doc)).to be_nil
        expect(sql_null_row.fetch(:raw_json)).to be_nil
        expect(sql_null_row.fetch(:tags)).to be_nil
        expect(sql_null_row.fetch(:scores)).to be_nil

        json_null_row = round_trip(
          adapter,
          columns,
          registry,
          doc: ValueRecord::Types::JSON_NULL,
          raw_json: ValueRecord::Types::JSON_NULL,
          tags: [],
          scores: []
        )
        expect(json_null_row.fetch(:doc)).to equal(ValueRecord::Types::JSON_NULL)
        expect(json_null_row.fetch(:raw_json)).to equal(ValueRecord::Types::JSON_NULL)
        expect(json_null_row.fetch(:tags)).to eql([]).and be_frozen
        expect(json_null_row.fetch(:scores)).to eql([]).and be_frozen

        empty_obj_row = round_trip(adapter, columns, registry, doc: {}, raw_json: [])
        expect(empty_obj_row.fetch(:doc)).to eql({}).and be_frozen
        expect(empty_obj_row.fetch(:raw_json)).to eql([]).and be_frozen

        empty_arr_row = round_trip(adapter, columns, registry, doc: [], raw_json: {})
        expect(empty_arr_row.fetch(:doc)).to eql([]).and be_frozen
        expect(empty_arr_row.fetch(:raw_json)).to eql({}).and be_frozen

        # Verify PostgreSQL stored SQL NULL vs jsonb 'null' distinctly on the server side.
        counts = adapter.execute(<<~SQL).rows.fetch(0)
          SELECT
            COUNT(*) FILTER (WHERE doc IS NULL),
            COUNT(*) FILTER (WHERE jsonb_typeof(doc) = 'null'),
            COUNT(*) FILTER (WHERE doc = '{}'::jsonb),
            COUNT(*) FILTER (WHERE doc = '[]'::jsonb)
          FROM json_array_samples
        SQL
        expect(counts.map(&:to_i)).to eq([1, 1, 1, 1])
      end
    end
  end

  describe "ValueRecord::Record integration with JSONB and array codecs" do
    it "tracks equality, changes, reverts, and immutability without mutating caller inputs or baseline" do
      registry = ValueRecord::Types.default_registry
      record_class = Class.new(ValueRecord::Record) do
        fields :id, :payload, :tags, types: {
          id: registry.resolve!(:int4),
          payload: registry.resolve!(:jsonb),
          tags: registry.resolve!(:_text)
        }
      end

      hydrated_payload = registry.resolve!(:jsonb).deserialize('{"role":"admin","flags":[true,false]}')
      hydrated_tags = registry.resolve!(:_text).deserialize('{alpha,"NULL",NULL}')
      record = record_class.send(
        :instantiate_snapshot,
        {id: 7, payload: hydrated_payload, tags: hydrated_tags}
      )

      expect(record.payload).to eql({"role" => "admin", "flags" => [true, false]}).and be_frozen
      expect(record.tags).to eql(["alpha", "NULL", nil]).and be_frozen
      expect(record.changed?).to be(false)
      expect(record.changes).to eql({})

      # Equivalent payload using Symbol keys normalizes to the baseline with no change.
      same = record.with(payload: {role: "admin", flags: [true, false]})
      expect(same).to eq(record)
      expect(same).to eql(record)
      expect(same.hash).to eq(record.hash)
      expect(same.changed?).to be(false)
      expect(same.changes).to eql({})

      # Replacing nested JSONB or array registers in changes, and reverting drops them out.
      caller_payload = {"role" => +"editor", "flags" => [true]}
      caller_tags = [+"beta", "gamma"]
      updated = record.with(payload: caller_payload, tags: caller_tags)

      expect(updated.changed?).to be(true)
      expect(updated.changed?(:payload)).to be(true)
      expect(updated.changed?(:tags)).to be(true)
      expect(updated.changes).to eql(
        payload: [{"role" => "admin", "flags" => [true, false]}, {"role" => "editor", "flags" => [true]}],
        tags: [["alpha", "NULL", nil], ["beta", "gamma"]]
      )
      expect(updated).not_to eq(record)
      expect(updated).not_to eql(record)

      # Mutating caller-owned collections after with() leaves the record and baseline untouched.
      expect(caller_payload).not_to be_frozen
      expect(caller_tags).not_to be_frozen
      caller_payload["role"].replace("tampered")
      caller_payload["flags"] << false
      caller_payload["extra"] = 1
      caller_tags.first.replace("tampered")
      caller_tags << "delta"

      expect(updated.payload).to eql({"role" => "editor", "flags" => [true]})
      expect(updated.tags).to eql(["beta", "gamma"])
      expect(record.payload).to eql({"role" => "admin", "flags" => [true, false]})
      expect(record.tags).to eql(["alpha", "NULL", nil])
      expect(updated.instance_variable_get(:@baseline)).to eql(
        id: 7,
        payload: {"role" => "admin", "flags" => [true, false]},
        tags: ["alpha", "NULL", nil]
      )

      reverted = updated.with(payload: {role: "admin", flags: [true, false]}, tags: ["alpha", "NULL", nil])
      expect(reverted.changed?).to be(false)
      expect(reverted.changes).to eql({})
      expect(reverted).to eq(record)
      expect(reverted).to eql(record)

      # SQL NULL vs JSON_NULL vs {} vs [] transitions are distinct changes.
      as_sql_null = record.with(payload: nil)
      as_json_null = record.with(payload: ValueRecord::Types::JSON_NULL)
      as_empty_obj = record.with(payload: {})
      as_empty_arr = record.with(payload: [])
      expect([as_sql_null, as_json_null, as_empty_obj, as_empty_arr].uniq.size).to eq(4)
      expect(as_sql_null.payload).to be_nil
      expect(as_json_null.payload).to equal(ValueRecord::Types::JSON_NULL)

      # Mutating caller-owned collections after new() leaves the new record untouched.
      new_payload = {"nested" => [+"v1"]}
      new_tags = [+"tag1"]
      unsaved = record_class.new(id: 8, payload: new_payload, tags: new_tags)
      new_payload["nested"].first.replace("v2")
      new_payload["nested"] << "v3"
      new_tags << "tag2"

      expect(unsaved.payload).to eql({"nested" => ["v1"]}).and be_frozen
      expect(unsaved.tags).to eql(["tag1"]).and be_frozen
    end
  end
end
