# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "weakref"

RSpec.describe "Upserter, write-where parity, RETURNING atomicity, and IndexCatalog GC (P1 #33-#35, #39, #51)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  it "uses configured locking_column instead of hardcoded :lock_version in upsert_all (P1 #33)" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE versioned_items (
        id serial PRIMARY KEY,
        code text NOT NULL UNIQUE,
        label text NOT NULL,
        rev integer NOT NULL DEFAULT 0
      )
    SQL

    adapter = @adapter
    model = Class.new(ValueRecord::Record) do
      table_name :versioned_items
      self.locking_column = :rev
      self.adapter = adapter
    end

    first = model.upsert_all([{code: "a", label: "one", rev: 0}], unique_by: :code, returning: :*)
    expect(first.rows.first.rev).to eq(0)

    second = model.upsert_all([{code: "a", label: "two", rev: 0}], unique_by: :code, returning: :*)
    expect(second.rows.first.label).to eq("two")
    expect(second.rows.first.rev).to eq(1)

    expect do
      model.upsert_all([{code: "a", label: "three", rev: 9}], unique_by: :code, update_only: [:rev])
    end.to raise_error(ArgumentError, /:rev/)
  end

  it "rejects duplicate conflict keys consistently regardless of batch_size (P1 #34)" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE dup_upsert_items (
        id serial PRIMARY KEY,
        code text NOT NULL UNIQUE,
        label text NOT NULL
      )
    SQL

    adapter = @adapter
    model = Class.new(ValueRecord::Record) do
      table_name :dup_upsert_items
      self.adapter = adapter
    end

    duplicate_rows = [
      {code: "same", label: "first"},
      {code: "same", label: "second"}
    ]

    [1, 2, 10].each do |batch_size|
      expect do
        model.upsert_all(duplicate_rows, unique_by: :code, batch_size:)
      end.to raise_error(ArgumentError, /Duplicate conflict key/)
    end

    expect(@connection.exec("SELECT COUNT(*) FROM dup_upsert_items").getvalue(0, 0).to_i).to eq(0)
  end

  it "keeps SELECT, update_all, and delete_all consistent for Arel.sql in where clauses (P1 #35)" do
    adapter = @adapter
    users = Class.new(ValueRecord::Record) do
      table_name :users
      self.adapter = adapter
    end

    # Passing Arel.sql inside an Arel predicate node is rejected across SELECT, update_all, and delete_all.
    expect { users.where(users.arel_table[:email].eq(ValueRecord::Arel.sql("now()"))).to_a }
      .to raise_error(ArgumentError, /SqlLiteral/)
    expect { users.where(users.arel_table[:email].eq(ValueRecord::Arel.sql("now()"))).update_all(bio: "x") }
      .to raise_error(ArgumentError, /SqlLiteral/)
    expect { users.where(users.arel_table[:email].eq(ValueRecord::Arel.sql("now()"))).delete_all }
      .to raise_error(ArgumentError, /SqlLiteral/)

    # Passing Arel.sql as a Hash value binds as a plain string in all three.
    expect(users.where(email: ValueRecord::Arel.sql("now()")).to_a).to eq([])
    expect(users.where(email: ValueRecord::Arel.sql("now()")).update_all(bio: "x")).to eq(0)
    expect(users.where(email: ValueRecord::Arel.sql("now()")).delete_all).to eq(0)
  end

  it "rejects out-of-range Date/Time values before INSERT so create! never autocommits unmappable rows (P1 #39)" do
    @connection.exec("CREATE TEMP TABLE dated_events (id serial PRIMARY KEY, happened_on date, happened_at timestamptz)")

    adapter = @adapter
    model = Class.new(ValueRecord::Record) do
      table_name :dated_events
      self.adapter = adapter
    end

    expect { model.create!(happened_on: Date.new(5_874_898, 1, 1)) }.to raise_error(ValueRecord::Types::CastError)
    expect { model.create!(happened_at: Time.utc(294_277, 1, 1)) }.to raise_error(ValueRecord::Types::CastError)

    expect(@connection.exec("SELECT COUNT(*) FROM dated_events").getvalue(0, 0).to_i).to eq(0)
  end

  it "releases Upserter::IndexCatalog entries when ephemeral table metadata is GC'd (P1 #51)" do
    catalog = ValueRecord::Persistence.const_get(:Upserter).const_get(:IndexCatalog)
    adapter = @adapter

    weak_indexes = nil
    loop_proc = lambda do
      @connection.exec("CREATE TEMP TABLE ephemeral_idx_test (id serial PRIMARY KEY, code text UNIQUE)")
      meta = ValueRecord::Schema::Introspector.new(adapter).inspect_table("ephemeral_idx_test")
      indexes = catalog.fetch(adapter, meta)
      weak_indexes = WeakRef.new(indexes)
      @connection.exec("DROP TABLE ephemeral_idx_test")
      nil
    end
    loop_proc.call

    10.times { GC.start(full_mark: true, immediate_sweep: true) }
    expect(weak_indexes.weakref_alive?).to be_falsy
  end
end
