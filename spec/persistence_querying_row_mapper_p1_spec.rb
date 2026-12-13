# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Persistence, querying and row mapping" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:model) do
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = :items
      klass.adapter = adapter
    end
  end

  after { connection.close }

  [ValueRecord::Querying, ValueRecord::Persistence, ValueRecord::Record].each do |source|
    it "shares configuration and validates registry overrides on #{source}", :aggregate_failures do
      parent = source.is_a?(Class) ? Class.new(source) : Class.new.extend(source)
      parent.adapter = Object.new.tap { |obj| obj.define_singleton_method(:execute) {} }
      parent.type_registry = ValueRecord::Types.default_registry.dup
      child = Class.new(parent)
      child.type_registry = nil
      expect(child.type_registry).to equal(parent.type_registry)
      expect(child.schema_cache).to equal(parent.schema_cache)
      invalid = Object.new.tap { |obj| obj.define_singleton_method(:for_column) {} }
      expect { child.type_registry = invalid }.to raise_error(ArgumentError, /resolve!/)
    end
  end

  it "reuses the root with a custom adapter and replaces it on configuration changes" do
    model.adapter = Object.new.tap { |obj| obj.define_singleton_method(:execute) {} }
    root = model.all
    expect(model.all).to equal(root)
    expect { model.adapter = adapter }.to change { model.query_executor.object_id }.and change { model.all.object_id }
    expect { model.schema_cache = ValueRecord::Schema::Cache.for_adapter(adapter) }.to change { model.all.object_id }
    expect { model.type_registry = model.type_registry.dup }.to change { model.all.object_id }
  end

  it "builds lazy predicates from the original table and its columns" do
    connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, code integer)")
    connection.exec("INSERT INTO items VALUES (7, 42)")
    connection.exec("CREATE TEMP TABLE archive (id integer PRIMARY KEY)")
    old = model.all
    model.table_name = :archive
    expect(old.where(id: 7).to_sql).to include('"items"."id" = $1')
    expect(old.where(code: "42").first.id).to eq(7)
    expect(model.where(id: 7).to_sql).to include('"archive"."id" = $1')
  end

  context "with an unregistered RETURNING column" do
    before do
      connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, code text, address inet DEFAULT '192.0.2.1')")
      connection.exec("INSERT INTO items (id, code) VALUES (1, 'original')")
    end

    [:create!, :update!, :delete!].each do |operation|
      it "rejects #{operation} before autocommit" do
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect do
          case operation
          when :create! then model.create!(id: 2)
          when :update! then model.update!(1, code: "changed")
          when :delete! then model.delete!(1)
          end
        end.to raise_error(ValueRecord::Types::UnknownTypeError)
        expect(connection.exec("SELECT id, code FROM items").values).to eq([["1", "original"]])
      end
    end

    [:explicit, :registry].each do |registration|
      it "accepts a #{registration} codec for all three writes" do
        codec = ValueRecord::Types.default_registry.resolve!(:text)
        if registration == :explicit
          model.attribute_types = {address: codec}
        else
          model.type_registry = model.type_registry.register(codec:, type_name: :inet)
        end
        expect(model.create!(id: 2).address).to eq("192.0.2.1")
        expect(model.update!(2, code: "changed").address).to eq("192.0.2.1")
        expect(model.delete!(2).address).to eq("192.0.2.1")
      end
    end
  end

  context "with dynamic PostgreSQL types" do
    before(:context) do
      TestSupport::TestDatabase.connect { |db| db.exec("CREATE EXTENSION IF NOT EXISTS citext") }
    end

    before do
      connection.exec("CREATE TEMP TABLE users (id integer PRIMARY KEY, email citext, tags citext[])")
      connection.exec("INSERT INTO users VALUES (1, 'A', '{One,Two}')")
      connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, user_id integer)")
      connection.exec("INSERT INTO items VALUES (2, 1)")
      stub_const("User", Class.new(ValueRecord::Record))
      User.adapter = adapter
      model.belongs_to :user
    end

    it "resolves aliases from root metadata without a catalog query" do
      User.table_metadata
      capture = adapter.capture_queries(include_schema: true) do
        User.select(email: :user_email, tags: :user_tags).to_a.first
      end
      expect(capture.result.user_email).to eq("A")
      expect(capture.result.user_tags).to eq(%w[One Two]).and be_frozen
      expect(capture.result.user_tags).to all(be_frozen)
      expect(capture.schema_events).to be_empty
    end

    it "caches the catalog lookup across fallback projections" do
      mapper = ValueRecord::RowMapper.new(model:, table_metadata: model.table_metadata, mode: :projection)
      result = adapter.execute("SELECT 'A'::citext AS label")
      capture = adapter.capture_queries(include_schema: true) do
        2.times { expect(mapper.map(result).first.label).to eq("A").and be_frozen }
      end
      expect(capture.schema_events.size).to eq(1)
    end

    [true, false].each do |warm|
      it "reads joined citext with cached metadata set to #{warm}" do
        model.table_metadata
        User.table_metadata if warm
        query = model.joins(:user).select(User.arel_table[:email])
        2.times do |index|
          capture = adapter.capture_queries(include_schema: true) { query.to_a.first }
          expect(capture.result.email).to eq("A").and be_frozen
          expect(capture.schema_events).to be_empty if warm || index.positive?
          expect(capture.application_events.size).to eq(1)
        end
      end
    end
  end

  [:record, :projection].each do |mode|
    it "deserializes registry values once for both #{mode} paths" do
      connection.exec("CREATE TEMP TABLE items (email text)")
      connection.exec("INSERT INTO items VALUES ('A')")
      codec = Class.new do
        def cast(value) = "cast:#{value}"
        def deserialize(value) = "read:#{value}"
      end.new.freeze
      registry = model.type_registry.register(codec:, type_name: :text, oid: 25)
      mapper = ValueRecord::RowMapper.new(model:, registry:, table_metadata: model.table_metadata, mode:)
      sql = "SELECT email FROM items"
      fallback = mapper.map(adapter.execute(sql)).first
      raw = adapter.execute_raw(sql) { |result| mapper.map_pg_result(result).first }
      [fallback, raw].each do |row|
        expect(row).to be_a((mode == :record) ? model : ValueRecord::Projection)
        expect(row.email).to eq("read:A").and be_frozen
      end
    end
  end

  context "with projection overrides" do
    before do
      connection.exec("CREATE TEMP TABLE items (id serial PRIMARY KEY, email text DEFAULT 'A', code text, qty integer)")
      cast_only = Class.new do
        def cast(value) = "cast:#{value}"
      end.new
      decoder = Class.new do
        def cast(value) = raise("unexpected cast")
        def deserialize(value) = "read:#{value}"
      end.new
      model.attribute_types = {email: cast_only, code: decoder}
    end

    it "applies both overrides only to compatible projection columns", :aggregate_failures do
      connection.exec("INSERT INTO items (code) VALUES ('B')")
      mapper = ValueRecord::RowMapper.new(model:, table_metadata: model.table_metadata, mode: :projection)
      expect(mapper.map(adapter.execute("SELECT email, code FROM items")).first.to_h).to eq(email: "cast:A", code: "read:B")
      expect(model.select(:email).to_a.first.email).to eq("cast:A").and be_frozen
      expect(model.select(:code).to_a.first.code).to eq("read:B").and be_frozen
      expect(model.select(id: :email).to_a.first.email).to eq(1)
      expect(model.select(id: :code).to_a.first.code).to eq(1)
    end

    it "casts partial bulk results and default primary keys", :aggregate_failures do
      expect(model.insert_all!([{}], returning: [:email]).rows).to eq([{email: "cast:A"}])
      expect(model.upsert_all([{id: 1, qty: 5}], unique_by: :id, returning: [:email]).rows).to eq([{email: "cast:A"}])
      id_codec = Class.new do
        def cast(value) = value + 10
      end.new
      model.attribute_types = {id: id_codec}
      expect(model.insert_all!([{}], returning: nil).rows).to eq([{id: 12}])
      expect(model.upsert_all([{qty: 6}], unique_by: :id, returning: nil).rows).to eq([{id: 13}])
    end
  end
end
