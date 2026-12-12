# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Reserved column shadowing and bulk ConstraintViolation cause sanitization" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "prevents a column named changes from hijacking Updater dirty tracking or escalating privileges" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE audited_accounts (
          id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
          role text NOT NULL,
          bio text,
          changes jsonb NOT NULL
        )
      SQL

      model = Class.new(ValueRecord::Record) do
        self.table_name = "audited_accounts"
      end
      model.adapter = adapter

      created = model.create!(role: "viewer", bio: "initial", changes: {"role" => ["viewer", "admin"]})
      expect(created.changes).to eq({})
      expect(created.to_h[:changes]).to eq({"role" => ["viewer", "admin"]})

      edited = created.with(bio: "updated bio")
      expect(edited).to be_changed
      expect(edited.changes).to eq({bio: ["initial", "updated bio"]})

      saved = model.update!(edited)
      expect(saved.role).to eq("viewer")
      expect(saved.bio).to eq("updated bio")
      expect(saved.to_h[:changes]).to eq({"role" => ["viewer", "admin"]})
    end
  end

  it "prevents columns named freeze, hash, and class from shadowing Object protocol methods" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE reserved_cols (
          id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
          "freeze" text NOT NULL,
          "hash" text NOT NULL,
          "class" text NOT NULL
        )
      SQL

      model = Class.new(ValueRecord::Record) do
        self.table_name = "reserved_cols"
      end
      model.adapter = adapter

      created = model.create!(freeze: "ice", hash: "sha256", class: "economy")
      loaded = model.find(created.id)

      expect(loaded).to be_frozen
      expect(loaded.class).to eq(model)
      expect(loaded.hash).to be_an(Integer)
      expect(loaded == created).to be(true)
      expect({loaded => :ok}[created]).to eq(:ok)
      expect(loaded.to_h).to include(freeze: "ice", hash: "sha256", class: "economy")
    end
  end

  it "strips raw PG::Error cause from ConstraintViolation on insert_all! and upsert_all" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE secrets (
          id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
          email text NOT NULL UNIQUE,
          token text NOT NULL CHECK (token <> 'forbidden-canary-token')
        )
      SQL

      model = Class.new(ValueRecord::Record) do
        self.table_name = "secrets"
      end
      model.adapter = adapter

      model.create!(email: "dup-canary@example.com", token: "ok")

      expect do
        model.insert_all!([{email: "dup-canary@example.com", token: "ok"}])
      end.to raise_error(ValueRecord::UniqueViolation) do |error|
        expect(error.cause).to be_nil
        expect(error.message).not_to include("dup-canary@example.com")
        expect(error.inspect).not_to include("dup-canary@example.com")
      end

      expect do
        model.upsert_all(
          [{email: "dup-canary@example.com", token: "forbidden-canary-token"}],
          unique_by: [:email]
        )
      end.to raise_error(ValueRecord::CheckViolation) do |error|
        expect(error.cause).to be_nil
        expect(error.message).not_to include("forbidden-canary-token")
        expect(error.inspect).not_to include("forbidden-canary-token")
      end
    end
  end
end
