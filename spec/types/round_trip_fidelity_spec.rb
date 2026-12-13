# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Non-scalar round-trip fidelity" do
  def with_transaction_adapter
    TestSupport::TestDatabase.ensure_database!
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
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

  describe "PostgreSQL array lower bounds" do
    it "preserves non-canonical lower bounds across deserialize, cast, and serialize while normalizing 1-based headers" do
      int_array = ValueRecord::Types.default_registry.resolve!(type_name: :_int4)

      zero_based = int_array.deserialize("[0:1]={1,2}")
      expect(zero_based).to eq([1, 2])
      expect(zero_based).to be_frozen
      expect(ValueRecord::Types::ArrayCodec.dimensional_array?(zero_based)).to be(true)
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(zero_based)).to be_nil
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(zero_based)).to eql([0]).and be_frozen
      expect(int_array.cast(zero_based)).to eql(zero_based)
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(int_array.cast(zero_based))).to eql([0])
      expect(int_array.deserialize(zero_based)).to eql(zero_based)
      expect(int_array.serialize(zero_based)).to eq("[0:1]={1,2}")

      multi_dim = int_array.deserialize("[-2:0][5:6]={{1,2},{3,4},{5,6}}")
      expect(multi_dim).to eq([[1, 2], [3, 4], [5, 6]])
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(multi_dim)).to eql([-2, 5]).and be_frozen
      expect(int_array.serialize(multi_dim)).to eq("[-2:0][5:6]={{1,2},{3,4},{5,6}}")

      mixed_bounds = int_array.deserialize("[1:2][-1:0]={{1,2},{3,4}}")
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(mixed_bounds)).to eql([1, -1]).and be_frozen
      expect(int_array.serialize(mixed_bounds)).to eq("[1:2][-1:0]={{1,2},{3,4}}")

      canonical = int_array.deserialize("[1:2]={1,2}")
      expect(canonical).to eql([1, 2])
      expect(ValueRecord::Types::ArrayCodec.dimensional_array?(canonical)).to be(false)
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(canonical)).to be_nil
      expect(int_array.serialize(canonical)).to eq("{1,2}")

      canonical_2d = int_array.deserialize("[1:2][1:2]={{1,2},{3,4}}")
      expect(canonical_2d).to eql([[1, 2], [3, 4]])
      expect(ValueRecord::Types::ArrayCodec.dimensional_array?(canonical_2d)).to be(false)
      expect(int_array.serialize(canonical_2d)).to eq("{{1,2},{3,4}}")

      [
        "[0:2]={1,2}",
        "[0:1][1:2]={1,2}",
        "[0:1]={{1,2},{3,4}}",
        "[2:1]={1}",
        "[0:1]={}",
        "[1:0]={}"
      ].each do |invalid|
        expect { int_array.deserialize(invalid, field: :nums) }.to raise_error(ValueRecord::Types::CastError)
      end
    end

    it "distinguishes arrays with different lower bounds in eql?, hash, ValueEquality, and Record#with" do
      int_array = ValueRecord::Types.default_registry.resolve!(type_name: :_int4)
      zero_based = int_array.deserialize("[0:1]={1,2}")
      zero_based_dup = int_array.deserialize("[0:1]={1,2}")
      two_based = int_array.deserialize("[2:3]={1,2}")
      canonical = [1, 2].freeze

      expect(zero_based).to eq(canonical)
      expect(zero_based).not_to eql(canonical)
      expect(zero_based).to eql(zero_based_dup)
      expect(zero_based.hash).to eq(zero_based_dup.hash)
      expect(zero_based).not_to eql(two_based)

      expect(ValueRecord::ValueEquality.eql?(zero_based, canonical)).to be(false)
      expect(ValueRecord::ValueEquality.eql?(zero_based, zero_based_dup)).to be(true)
      expect(ValueRecord::ValueEquality.eql?(zero_based, two_based)).to be(false)
      expect(ValueRecord::ValueEquality.hash_value(zero_based)).to eq(ValueRecord::ValueEquality.hash_value(zero_based_dup))
      expect(ValueRecord::ValueEquality.hash_value(zero_based)).not_to eq(ValueRecord::ValueEquality.hash_value(two_based))
      expect(ValueRecord::ValueEquality.hash_value(zero_based)).not_to eq(ValueRecord::ValueEquality.hash_value(canonical))

      record_class = Class.new(ValueRecord::Record) do
        fields :id, :nums, types: {
          id: ValueRecord::Types.default_registry.resolve!(:int4),
          nums: int_array
        }
      end

      snapshot = record_class.send(:instantiate_snapshot, {id: 1, nums: zero_based})
      expect(snapshot.nums).to eql(zero_based)
      expect(snapshot.with(nums: zero_based_dup).changed?).to be(false)
      expect(snapshot.with(nums: two_based).changed?(:nums)).to be(true)

      replaced = snapshot.with(nums: [1, 2])
      expect(replaced.changed?(:nums)).to be(true)
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(replaced.nums)).to be_nil
      expect(replaced).not_to eql(snapshot)
    end

    it "updates and deletes only the matching lower-bound row in PostgreSQL when int4[] is the primary key" do
      with_transaction_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE TABLE array_pk_bounds (
            id int4[] PRIMARY KEY,
            label text NOT NULL,
            payload int4[]
          )
        SQL
        conn.exec(<<~SQL)
          INSERT INTO array_pk_bounds (id, label, payload) VALUES
            ('[0:1]={1,2}'::int4[], 'zero_based', '[0:1]={1,2}'::int4[]),
            ('{1,2}'::int4[], 'one_based', '{1,2}'::int4[]),
            ('[-1:0][2:3]={{1,2},{3,4}}'::int4[], 'multi_dim', '[-1:0][2:3]={{1,2},{3,4}}'::int4[])
        SQL

        model = build_model(adapter, "array_pk_bounds")
        rows = model.all.to_a
        zero_row = rows.find { |r| r.label == "zero_based" }
        one_row = rows.find { |r| r.label == "one_based" }
        multi_row = rows.find { |r| r.label == "multi_dim" }

        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(zero_row.id)).to eq([0])
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(one_row.id)).to be_nil
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(multi_row.id)).to eq([-1, 2])

        # Replacing 0-based payload with plain Ruby [1, 2] is detected as a real change and persists 1-based bounds.
        edited_zero = zero_row.with(label: "zero_updated", payload: [1, 2])
        expect(edited_zero.changed?(:payload)).to be(true)
        saved_zero = model.update!(edited_zero)

        expect(saved_zero.label).to eq("zero_updated")
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(saved_zero.id)).to eq([0])
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(saved_zero.payload)).to be_nil

        raw_rows = conn.exec("SELECT id::text, label, payload::text FROM array_pk_bounds ORDER BY label").values
        expect(raw_rows).to eq([
          ["[-1:0][2:3]={{1,2},{3,4}}", "multi_dim", "[-1:0][2:3]={{1,2},{3,4}}"],
          ["{1,2}", "one_based", "{1,2}"],
          ["[0:1]={1,2}", "zero_updated", "{1,2}"]
        ])

        # Multi-dimensional non-1 lower bounds round-trip identically on update!
        saved_multi = model.update!(multi_row.with(label: "multi_updated"))
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(saved_multi.id)).to eq([-1, 2])
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(saved_multi.payload)).to eq([-1, 2])

        # delete! removes ONLY the [0:1]={1,2} row and leaves {1,2} untouched.
        deleted = model.delete!(saved_zero)
        expect(deleted.label).to eq("zero_updated")
        expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(deleted.id)).to eq([0])

        remaining = conn.exec("SELECT id::text, label FROM array_pk_bounds ORDER BY label").values
        expect(remaining).to eq([
          ["[-1:0][2:3]={{1,2},{3,4}}", "multi_updated"],
          ["{1,2}", "one_based"]
        ])
      end
    end
  end

  describe "Declared jsonb[][] columns holding 1D arrays" do
    it "preserves pg_dimensions: 1 on 1D arrays decoded by a dimensions: 2 jsonb[][] codec across cast and serialize" do
      jsonb_2d = ValueRecord::Types::ArrayCodec.new(
        element_codec: ValueRecord::Types::JsonCodec.new(:jsonb),
        type_name: :_jsonb,
        dimensions: 2
      )

      one_d = jsonb_2d.deserialize('{"[1]","[2]"}')
      expect(one_d).to eq([[1], [2]])
      expect(one_d).to be_frozen
      expect(ValueRecord::Types::ArrayCodec.dimensional_array?(one_d)).to be(true)
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(one_d)).to eq(1)
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(one_d)).to be_nil

      cast_one_d = jsonb_2d.cast(one_d)
      expect(cast_one_d).to eql(one_d)
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(cast_one_d)).to eq(1)
      expect(jsonb_2d.deserialize(one_d)).to eql(one_d)
      expect(jsonb_2d.serialize(one_d)).to eq("{[1],[2]}")

      comma_one_d = jsonb_2d.deserialize('{"[1,2]","[3,4]"}')
      expect(comma_one_d).to eq([[1, 2], [3, 4]])
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(comma_one_d)).to eq(1)
      expect(jsonb_2d.serialize(comma_one_d)).to eq('{"[1,2]","[3,4]"}')

      two_d = jsonb_2d.deserialize("{{1},{2}}")
      expect(two_d).to eq([[1], [2]])
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(two_d)).to eq(2)
      expect(jsonb_2d.serialize(two_d)).to eq("{{1},{2}}")

      expect(one_d).not_to eql(two_d)
      expect(ValueRecord::ValueEquality.eql?(one_d, two_d)).to be(false)

      # Non-1 lower bounds on a 1D jsonb array inside jsonb[][] also preserve both dimensions and lower bounds.
      zero_one_d = jsonb_2d.deserialize('[0:1]={"[1]","[2]"}')
      expect(ValueRecord::Types::ArrayCodec.pg_dimensions(zero_one_d)).to eq(1)
      expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(zero_one_d)).to eq([0])
      expect(jsonb_2d.serialize(zero_one_d)).to eq("[0:1]={[1],[2]}")
    end

    it "updates and deletes only the 1D row in PostgreSQL when jsonb[][] is the primary key" do
      with_transaction_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE TABLE jsonb_2d_pk (
            id jsonb[][] PRIMARY KEY,
            label text NOT NULL
          )
        SQL
        conn.exec(<<~SQL)
          INSERT INTO jsonb_2d_pk (id, label) VALUES
            ('{"[1]","[2]"}'::jsonb[][], 'one_d'),
            ('{{1},{2}}'::jsonb[][], 'two_d')
        SQL

        model = build_model(adapter, "jsonb_2d_pk")
        rows = model.all.to_a
        one_d_row = rows.find { |r| r.label == "one_d" }
        two_d_row = rows.find { |r| r.label == "two_d" }

        expect(one_d_row.id).to eq([[1], [2]])
        expect(two_d_row.id).to eq([[1], [2]])
        expect(ValueRecord::Types::ArrayCodec.pg_dimensions(one_d_row.id)).to eq(1)
        expect(ValueRecord::Types::ArrayCodec.pg_dimensions(two_d_row.id)).to eq(2)
        expect(one_d_row.id).not_to eql(two_d_row.id)

        updated = model.update!(one_d_row.with(label: "one_d_updated"))
        expect(updated.label).to eq("one_d_updated")
        expect(ValueRecord::Types::ArrayCodec.pg_dimensions(updated.id)).to eq(1)

        after_update = conn.exec("SELECT array_ndims(id), id::text, label FROM jsonb_2d_pk ORDER BY label").values
        expect(after_update).to eq([
          ["1", "{[1],[2]}", "one_d_updated"],
          ["2", "{{1},{2}}", "two_d"]
        ])

        deleted = model.delete!(updated)
        expect(deleted.label).to eq("one_d_updated")
        expect(ValueRecord::Types::ArrayCodec.pg_dimensions(deleted.id)).to eq(1)

        remaining = conn.exec("SELECT array_ndims(id), id::text, label FROM jsonb_2d_pk ORDER BY label").values
        expect(remaining).to eq([
          ["2", "{{1},{2}}", "two_d"]
        ])
      end
    end
  end

  describe "High-precision jsonb decimals" do
    it "preserves high-precision decimals and huge exponents as frozen BigDecimal while keeping exact Floats" do
      codec = ValueRecord::Types::JsonCodec.new(:jsonb)

      high_prec = codec.deserialize("0.10000000000000001")
      expect(high_prec).to be_instance_of(BigDecimal).and be_frozen
      expect(high_prec).to eql(BigDecimal("0.10000000000000001"))
      expect(codec.serialize(high_prec)).to eq("0.10000000000000001")

      normal_float = codec.deserialize("1.25")
      expect(normal_float).to be_instance_of(Float)
      expect(normal_float).to eql(1.25)
      expect(codec.serialize(normal_float)).to eq("1.25")

      tenth = codec.deserialize("0.1")
      expect(tenth).to be_instance_of(Float)
      expect(tenth).to eql(0.1)
      expect(high_prec).not_to eql(tenth)

      nested = codec.deserialize('{"exact":0.10000000000000001,"list":[1.25,-0.10000000000000001]}')
      expect(nested.fetch("exact")).to be_instance_of(BigDecimal).and be_frozen
      expect(nested.fetch("list")[0]).to be_instance_of(Float)
      expect(nested.fetch("list")[1]).to be_instance_of(BigDecimal).and be_frozen
      expect(codec.serialize(nested)).to eq('{"exact":0.10000000000000001,"list":[1.25,-0.10000000000000001]}')

      huge = codec.deserialize("1e309")
      expect(huge).to be_instance_of(BigDecimal).and be_frozen
      expect(huge).to eql(BigDecimal("1e309"))
      expect(codec.serialize(huge)).to eq("1e309")

      tiny = codec.deserialize("1.5e-400")
      expect(tiny).to be_instance_of(BigDecimal).and be_frozen
      expect(tiny).to eql(BigDecimal("1.5e-400"))
      expect(codec.serialize(tiny)).to eq("1.5e-400")
      expect(codec.serialize(BigDecimal("1.5e-200"))).to eq("1.5e-200")

      neg_huge = codec.cast(BigDecimal("-1.25e500"))
      expect(neg_huge).to be_frozen
      expect(codec.serialize(neg_huge)).to eq("-1.25e500")

      # Huge exponent serialization completes rapidly without O(exponent) string expansion.
      extreme = BigDecimal("1e500000")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      encoded_extreme = codec.serialize(extreme)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      expect(encoded_extreme).to eq("1e500000")
      expect(elapsed).to be < 0.1

      [BigDecimal::NAN, BigDecimal::INFINITY, -BigDecimal::INFINITY].each do |non_finite|
        %i[cast serialize deserialize].each do |operation|
          expect { codec.public_send(operation, non_finite, field: :payload) }
            .to raise_error(ValueRecord::Types::CastError) do |error|
              expect(error).to have_attributes(field: :payload, type_name: :jsonb, cause: nil)
            end
        end
      end
    end

    it "updates and deletes only the high-precision decimal row in PostgreSQL when jsonb is the primary key" do
      with_transaction_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE TABLE jsonb_decimal_pk (
            id jsonb PRIMARY KEY,
            label text NOT NULL,
            payload jsonb
          )
        SQL
        conn.exec(<<~SQL)
          INSERT INTO jsonb_decimal_pk (id, label, payload) VALUES
            ('0.10000000000000001'::jsonb, 'high_prec', '{"amount":0.10000000000000001}'::jsonb),
            ('0.1'::jsonb, 'plain_float', '{"amount":0.1}'::jsonb),
            ('1.5e-400'::jsonb, 'subnormal', '{"huge":1e309,"tiny":1.5e-400}'::jsonb)
        SQL

        model = build_model(adapter, "jsonb_decimal_pk")
        rows = model.all.to_a
        high_prec_row = rows.find { |r| r.label == "high_prec" }
        plain_row = rows.find { |r| r.label == "plain_float" }
        subnormal_row = rows.find { |r| r.label == "subnormal" }

        expect(high_prec_row.id).to be_instance_of(BigDecimal).and be_frozen
        expect(high_prec_row.id).to eql(BigDecimal("0.10000000000000001"))
        expect(plain_row.id).to be_instance_of(Float)
        expect(plain_row.id).to eql(0.1)
        expect(subnormal_row.id).to be_instance_of(BigDecimal).and be_frozen
        expect(subnormal_row.id).to eql(BigDecimal("1.5e-400"))

        updated = model.update!(high_prec_row.with(label: "high_prec_updated"))
        expect(updated.label).to eq("high_prec_updated")
        expect(updated.id).to eql(BigDecimal("0.10000000000000001"))
        expect(updated.payload.fetch("amount")).to eql(BigDecimal("0.10000000000000001"))

        after_update = conn.exec("SELECT id::text, label FROM jsonb_decimal_pk ORDER BY label").values
        expect(after_update).to eq([
          ["0.10000000000000001", "high_prec_updated"],
          ["0.1", "plain_float"],
          [BigDecimal("1.5e-400").to_s("F"), "subnormal"]
        ])

        updated_sub = model.update!(subnormal_row.with(label: "subnormal_updated"))
        expect(updated_sub.id).to eql(BigDecimal("1.5e-400"))
        expect(updated_sub.payload.fetch("tiny")).to eql(BigDecimal("1.5e-400"))

        deleted = model.delete!(updated)
        expect(deleted.label).to eq("high_prec_updated")
        expect(deleted.id).to eql(BigDecimal("0.10000000000000001"))

        remaining = conn.exec("SELECT id::text, label FROM jsonb_decimal_pk ORDER BY label").values
        expect(remaining).to eq([
          ["0.1", "plain_float"],
          [BigDecimal("1.5e-400").to_s("F"), "subnormal_updated"]
        ])
      end
    end
  end
end
