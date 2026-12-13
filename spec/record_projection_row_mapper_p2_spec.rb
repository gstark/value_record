# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Record, projection and row mapping" do
  let(:model) { Class.new(ValueRecord::Record) }

  it "accepts unchanged NaN primary keys and rejects a change in the sign of zero" do
    [Float::NAN, BigDecimal("NaN")].each do |id|
      record = model.send(:from_read_row, {id: id})
      expect(record.with(id: record.id)).not_to be_changed
    end

    record = model.send(:from_read_row, {id: 0.0})
    expect { record.with(id: -0.0) }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
  end

  it "keeps a loaded parent for NaN and drops it for a change in the sign of zero" do
    stub_const("Parent", Class.new(ValueRecord::Record))
    Parent.fields :id
    model.fields :parent_id, :label
    model.belongs_to :parent
    [Float::NAN, BigDecimal("NaN"), 0.0].each do |id|
      child = model.new(parent_id: id, label: "a")
      parent = Parent.new(id: id)
      loaded = model.send(:with_loaded_associations, child, parent: parent)
      expect(loaded.with(parent_id: id, label: "b").association(:parent)).to equal(parent)
      expect(loaded.with(parent_id: -0.0)).not_to be_association_loaded(:parent)
    end
  end

  it "rejects duplicate normalized projection keys in either order" do
    [{"x" => 1, :x => 2}, {:x => 1, "x" => 2}].each do |attributes|
      expect { ValueRecord::Projection.new(attributes) }.to raise_error(ArgumentError, /duplicate attribute: :x/)
    end
  end

  it "preserves PostgreSQL array bounds on an unsaved record after a Marshal round trip" do
    stub_const("Item", model)
    model.fields :tags
    tags = ValueRecord::Types.default_registry.resolve!(oid: 1009).deserialize("[0:1]={one,two}")
    original = model.new(tags: tags)
    loaded = Marshal.load(Marshal.dump(original))

    expect(loaded).to eql(original)
    expect(loaded).to be_new_record
    expect(loaded.tags).to be_frozen
    expect(loaded.tags.first).to be_frozen
    expect(ValueRecord::Types::ArrayCodec.pg_lower_bounds(loaded.tags)).to eq([0]).and be_frozen
  end

  context "with PostgreSQL" do
    before(:context) { TestSupport::TestDatabase.ensure_database! }

    let(:connection) { TestSupport::TestDatabase.connect }
    before do
      model.table_name = :items
      model.adapter = ValueRecord::Adapter.from_connection(connection)
    end

    after { connection.close }

    it "hydrates each row of a zero-column table as a persisted empty record" do
      connection.exec("CREATE TEMP TABLE empty (); INSERT INTO empty DEFAULT VALUES")
      model.table_name = :empty
      rows = model.all.to_a
      expect(rows.size).to eq(1)
      expect(rows.first).to be_a(model).and be_frozen.and be_persisted
      expect(rows.first.to_h).to eq({})
      expect(model.count).to eq(1)
      expect { Class.new(ValueRecord::Record).fields }.to raise_error(ArgumentError)
    end

    it "restores a frozen record with its baseline, loaded associations and pending writes" do
      stub_const("Item", model)
      model.belongs_to :parent, class_name: "Item"
      connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, parent_id integer, label text, payload jsonb)")
      parent = model.create!(id: 1, label: "parent")
      child = model.create!(id: 2, parent_id: 1, label: "old", payload: {"tags" => ["one"]})
      original = model.send(:with_loaded_associations, child, parent: parent).with(label: "new")

      loaded = Marshal.load(Marshal.dump(original))
      expect(loaded).to be_frozen
      expect(loaded).to eq(original).and eql(original)
      expect(loaded.hash).to eq(original.hash)
      expect(loaded.persisted?).to eq(original.persisted?)
      expect(loaded.changes).to eq(original.changes)
      expect(loaded.loaded_associations).to eq(original.loaded_associations)
      expect(loaded.association(:parent)).to be_frozen
      expect([loaded.members, loaded.to_h, loaded.changes, loaded.changes[:label],
        loaded.changes[:label].first, loaded.loaded_associations, loaded.payload,
        loaded.payload["tags"]]).to all(be_frozen)
      expect { loaded.payload["tags"].first << "!" }.to raise_error(FrozenError)
      expect { loaded.label << "!" }.to raise_error(FrozenError)
      expect(loaded.with(label: "old")).not_to be_changed
      expect(model.update!(loaded).label).to eq("new")
      expect(model.find(2).label).to eq("new")
    end

    it "rejects years below the codec bounds after converting timestamps to UTC", :aggregate_failures do
      connection.exec("SET TIME ZONE INTERVAL '+05:00' HOUR TO MINUTE")
      mapper = ValueRecord::RowMapper.new
      ["'4713-01-01 00:00:00+05 BC'::timestamptz", "'4714-12-31 BC'::date"].each do |literal|
        sql = "SELECT #{literal} AS observed"
        expect { mapper.map_pg_result(connection.exec(sql)) }.to raise_error(ValueRecord::Types::CastError)
        expect { mapper.map(ValueRecord::RowMapper.extract_fallback_result(connection.exec(sql))) }
          .to raise_error(ValueRecord::Types::CastError)
      end
    end

    it "maps the same frozen UTC times and Gregorian dates in either column order and on fallback" do
      connection.exec(<<~SQL)
        SET TIME ZONE INTERVAL '+05:00' HOUR TO MINUTE;
        CREATE TEMP TABLE items (observed timestamptz, day date);
        INSERT INTO items VALUES
          ('4713-01-01 05:00:00+05 BC', '4713-01-01 BC'),
          ('0001-01-01 00:00:00+05', '0001-01-01'),
          ('10000-02-03 12:00:00+05', '10000-02-03'),
          ('294276-12-31 23:59:59.999999+00', '5874897-12-31')
      SQL
      mapper = ValueRecord::RowMapper.new(model:, table_metadata: model.table_metadata)
      sql = "SELECT observed, day FROM items ORDER BY day"
      ordered = mapper.map_pg_result(connection.exec(sql))
      reordered = mapper.map_pg_result(connection.exec("SELECT day, observed FROM items ORDER BY day"))
      fallback = mapper.map(ValueRecord::RowMapper.extract_fallback_result(connection.exec(sql)))

      [ordered, reordered, fallback].each do |rows|
        expect(rows.map(&:observed)).to eq([
          Time.utc(-4712), Time.utc(0, 12, 31, 19), Time.utc(10_000, 2, 3, 7),
          Time.utc(294_276, 12, 31, 23, 59, 59, 999_999)
        ])
        expect(rows.map(&:day)).to eq([
          Date.new(-4712, 1, 1, Date::GREGORIAN), Date.new(1, 1, 1, Date::GREGORIAN),
          Date.new(10_000, 2, 3, Date::GREGORIAN), Date.new(5_874_897, 12, 31, Date::GREGORIAN)
        ])
        rows.each do |row|
          expect(row.observed).to be_utc.and be_frozen
          expect(row.day).to be_frozen
          expect(row.day.start).to eq(Date::GREGORIAN)
        end
      end
    end
  end
end
