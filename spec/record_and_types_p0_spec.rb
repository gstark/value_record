# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Record atomic schema binding and Types P0 hardening" do
  describe "Record atomic schema binding and GeneratedReaders synchronization" do
    it "publishes initial bind_schema atomically so concurrent Record.new never returns an empty to_h" do
      model = Class.new(ValueRecord::Record)
      barrier = Queue.new
      resume_bind = Queue.new
      # Pause inside build_caster during bind_schema to expose any non-atomic publication
      # window between @schema_loaded = true and @schema_casters / GeneratedReaders setup.
      yielding_codec = Class.new do
        define_method(:cast) { |value| value }

        define_method(:method) do |name|
          if name == :cast
            barrier << :in_rebuild
            resume_bind.pop
          end
          super(name)
        end
      end.new

      writer = Thread.new do
        model.bind_schema(%i[id name], types: {name: yielding_codec})
      end

      barrier.pop
      observed = begin
        model.new(id: 1, name: "Ada")
      rescue ValueRecord::SchemaNotLoadedError => e
        e
      end
      resume_bind << :go
      writer.join

      # Before atomic publication completes, Record.new must raise SchemaNotLoadedError
      # rather than returning a torn record with to_h == {}.
      expect(observed).to be_a(ValueRecord::SchemaNotLoadedError)

      after_bind = model.new(id: 1, name: "Ada")
      expect(after_bind.to_h).to eq({id: 1, name: "Ada"})
      expect(after_bind.members).to eq(%i[id name])
    end

    it "synchronizes concurrent bind_schema column drops/adds with Record.new and readers without NameError or torn state" do
      model = Class.new(ValueRecord::Record)
      wide_cols = %i[id name] + Array.new(30) { |i| :"col_#{i}" }
      narrow_cols = %i[id name]
      model.bind_schema(wide_cols)

      errors = Queue.new
      stop = false

      writers = Array.new(4) do |idx|
        Thread.new do
          60.times do |i|
            cols = (i + idx).even? ? wide_cols : narrow_cols
            model.bind_schema(cols)
          end
        rescue => e
          errors << e
        end
      end

      readers = Array.new(4) do
        Thread.new do
          until stop
            begin
              record = model.new(id: 1, name: "Ada")
              if record.to_h.empty? || record.to_h.keys != record.members || record.id != 1 || record.name != "Ada"
                errors << RuntimeError.new("Torn record state: members=#{record.members.inspect}, to_h=#{record.to_h.inspect}")
              end
              record.respond_to?(:col_0)
            rescue => e
              errors << e
            end
            Thread.pass
          end
        end
      end

      writers.each(&:join)
      stop = true
      readers.each(&:join)

      collected = []
      collected << errors.pop until errors.empty?
      expect(collected).to be_empty
    end

    it "keeps attribute_types= and fields synchronized with bind_schema under concurrency" do
      model = Class.new(ValueRecord::Record)
      int_codec = ValueRecord::Types.default_registry.resolve!(:int4)
      text_codec = ValueRecord::Types.default_registry.resolve!(:text)
      model.fields(:id, :name, types: {id: int_codec, name: text_codec})

      errors = Queue.new
      stop = false

      mutator = Thread.new do
        60.times do |i|
          if i.even?
            model.attribute_types = {id: int_codec, name: text_codec}
          else
            model.fields(:id, :name, types: {id: int_codec})
          end
        end
      rescue => e
        errors << e
      end

      readers = Array.new(3) do
        Thread.new do
          until stop
            begin
              record = model.new(id: "42", name: "Ada")
              if record.id != 42 || record.name != "Ada" || record.to_h != {id: 42, name: "Ada"}
                errors << RuntimeError.new("Inconsistent cast state: #{record.to_h.inspect}")
              end
            rescue => e
              errors << e
            end
            Thread.pass
          end
        end
      end

      mutator.join
      stop = true
      readers.each(&:join)

      collected = []
      collected << errors.pop until errors.empty?
      expect(collected).to be_empty
    end
  end

  describe "FloatCodec underflow rejection" do
    let(:codec) { ValueRecord::Types.default_registry.resolve!(:float8) }

    it "rejects non-zero BigDecimal and String values that underflow float64 to zero with Types::RangeError" do
      underflow_inputs = [
        BigDecimal("1e-400"),
        BigDecimal("-1e-400"),
        BigDecimal("1e-324"),
        "1e-400",
        "-1e-400",
        "+1e-400",
        "1e-324",
        "-1e-324",
        "0.0000000001e-320",
        "1e-999999999999999999999"
      ]

      underflow_inputs.each do |input|
        expect { codec.cast(input, field: :score) }
          .to raise_error(ValueRecord::Types::RangeError) do |error|
            expect(error.field).to eq(:score)
            expect(error.type_name).to eq(:float)
            expect(error.message).not_to include("400")
            expect(error.message).not_to include("324")
          end
        expect { codec.serialize(input, field: :score) }
          .to raise_error(ValueRecord::Types::RangeError)
      end

      [10**400, -(10**400), BigDecimal("1e400"), BigDecimal("-1e400"), "1e400", "-1e400"].each do |overflow|
        expect { codec.cast(overflow, field: :score) }
          .to raise_error(ValueRecord::Types::RangeError) do |error|
            expect(error.field).to eq(:score)
          end
      end
    end

    it "accepts genuine zero values and smallest IEEE-754 float64 subnormals cleanly" do
      ["0", "-0", "0.0", "-0.0", "+0.0", ".0", "-.0", "0e-400", "-0.0e-400", "0e400", BigDecimal(0), BigDecimal("-0.0"), 0, 0.0, -0.0].each do |zero|
        result = codec.cast(zero, field: :score)
        expect(result).to be_a(Float)
        expect(result).to be_zero
      end

      expect(codec.cast("5e-324", field: :score)).to eql(5.0e-324)
      expect(codec.cast(BigDecimal("5e-324"), field: :score)).to eql(5.0e-324)
    end

    it "rejects float underflow before hitting PostgreSQL on create! and where while persisting genuine zeros" do
      TestSupport::TestDatabase.ensure_database!

      TestSupport::TestDatabase.with_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec("CREATE TEMP TABLE float_underflow_samples (id serial PRIMARY KEY, score double precision, ratio real)")

        model = Class.new(ValueRecord::Record) do
          table_name :float_underflow_samples
          self.adapter = adapter
        end

        expect { model.create!(score: "1e-400") }
          .to raise_error(ValueRecord::Types::RangeError) { |e| expect(e.field).to eq(:score) }
        expect { model.create!(score: BigDecimal("-1e-400")) }
          .to raise_error(ValueRecord::Types::RangeError) { |e| expect(e.field).to eq(:score) }
        expect { model.create!(ratio: "1e-400") }
          .to raise_error(ValueRecord::Types::RangeError) { |e| expect(e.field).to eq(:ratio) }
        expect { model.where(score: "1e-400").to_a }
          .to raise_error(ValueRecord::Types::RangeError) { |e| expect(e.field).to eq(:score) }
        expect(model.count).to eq(0)

        zero_row = model.create!(score: "0e-400", ratio: BigDecimal("-0.0"))
        subnormal_row = model.create!(score: "5e-324", ratio: "0.0")
        expect(model.find(zero_row.id).score).to eq(0.0)
        expect(model.find(zero_row.id).ratio).to eq(0.0)
        expect(model.find(subnormal_row.id).score).to eql(5.0e-324)
        expect(model.where(score: BigDecimal(0)).pluck(:id)).to eq([zero_row.id])
      end
    end
  end

  describe "PreSerializedCodec bind immutability" do
    it "freezes and copies serialized bind values so mutating caller inputs does not tamper with where binds or live queries" do
      TestSupport::TestDatabase.ensure_database!

      TestSupport::TestDatabase.with_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec("CREATE TEMP TABLE custom_codec_users (id text PRIMARY KEY, label text)")
        connection.exec_params("INSERT INTO custom_codec_users (id, label) VALUES ($1, $2), ($3, $4)", ["7", "seven", "8", "eight"])

        passthrough_codec = Class.new do
          def cast(value)
            value
          end

          def serialize(value)
            value
          end

          def deserialize(value)
            value
          end
        end.new

        model = Class.new(ValueRecord::Record) do
          table_name :custom_codec_users
          self.adapter = adapter
          self.attribute_types = {id: passthrough_codec}
        end

        id = +"7"
        relation = model.where(id:)
        expect(id).not_to be_frozen

        id.replace("8")

        expect(relation.where_clause.to_h).to eq({"id" => "7"})
        expect(relation.compiled_query.binds).to eq(["7"])
        expect(relation.compiled_query.binds.first).to be_frozen
        expect(relation.pluck(:id, :label)).to eq([["7", "seven"]])
      end
    end

    it "deep-freezes mutable composite serialized values and isolates PreSerializedCodec from deserialize mutation" do
      shared_buffer = [+"alpha", {"nested" => +"beta"}]
      mutating_codec = Class.new do
        define_method(:cast) { |value| value }
        define_method(:serialize) { |_value| shared_buffer }
        define_method(:deserialize) do |encoded|
          encoded.first.replace("deserialized-mutation")
          encoded
        end
      end.new

      column = ValueRecord::Schema::ColumnMetadata.new(
        name: :payload,
        position: 1,
        oid: 25,
        sql_type: "text",
        type_name: "text",
        type_modifier: -1,
        nullable: true,
        default_sql: nil,
        identity: nil,
        generated: nil,
        generated_sql: nil,
        primary_key: false
      )
      override_codec = ValueRecord::Types.codec_for_model_column(
        nil,
        column,
        ValueRecord::Types.default_registry,
        attribute_types: {payload: mutating_codec}
      )

      _coerced, bind_type = ValueRecord::Types.prepare_bind(override_codec, "input", field: :payload)

      shared_buffer[1]["nested"].replace("mutated-after")
      shared_buffer << "injected"

      encoded = bind_type.serialize(nil, field: :payload)
      expect(encoded).to eq(["alpha", {"nested" => "beta"}])
      expect(encoded).to be_frozen
      expect(encoded[0]).to be_frozen
      expect(encoded[1]).to be_frozen
      expect(encoded[1]["nested"]).to be_frozen
    end
  end
end
