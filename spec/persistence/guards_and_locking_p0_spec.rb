# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"

RSpec.describe ValueRecord::Persistence, "single-row guards and locking" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  let(:model) do
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence
    end
    klass.table_name = :guard_rows
    klass.adapter = @adapter
    klass
  end

  it "checks immediate uniqueness, column collation and default operator class in one query" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE guard_rows (
        id integer PRIMARY KEY DEFERRABLE, code integer UNIQUE DEFERRABLE,
        label text COLLATE "default", pattern text, name text UNIQUE
      );
      CREATE UNIQUE INDEX ON guard_rows (label COLLATE "C");
      CREATE UNIQUE INDEX ON guard_rows (pattern text_pattern_ops);
    SQL
    queries = @adapter.capture_queries(include_schema: true) do
      ValueRecord::Schema::Introspector.new(@adapter).inspect_table(:guard_rows)
    end
    expect(queries.events.size).to eq(1)
    expect(queries.result.columns.to_h { |column| [column.name, column.unique] })
      .to eq(id: false, code: false, label: false, pattern: false, name: true)
  end

  it "rejects batching and rolls back multi-row writes while a primary key is deferred" do
    @connection.exec("CREATE TEMP TABLE guard_rows (id integer PRIMARY KEY DEFERRABLE INITIALLY DEFERRED, name text)")
    expect { model.find_each.to_a }.to raise_error(ArgumentError, /unique constraint or unique index/)

    @adapter.transaction do
      @connection.exec("INSERT INTO guard_rows VALUES (1, 'a'), (1, 'b')")
      expect { model.update!(1, name: "changed") }.to raise_error(ValueRecord::Error, /got 2/)
      expect { model.delete!(1) }.to raise_error(ValueRecord::Error, /got 2/)
      expect(@connection.exec("SELECT name FROM guard_rows ORDER BY name").values).to eq([["a"], ["b"]])
      @connection.exec("DELETE FROM guard_rows")
    end
  end

  context "with an execute-only adapter" do
    before do
      adapter = Object.new
      adapter.define_singleton_method(:execute, @adapter.method(:execute).to_proc)
      model.adapter = adapter
      model.schema_cache = @adapter.default_schema_cache
    end

    it "refuses updates and deletes without SQL when the configured key is not unique" do
      @connection.exec("CREATE TEMP TABLE guard_rows (id integer, name text)")
      @connection.exec("INSERT INTO guard_rows VALUES (1, 'a'), (1, 'b')")
      model.primary_key = :id
      row = model.take
      queries = @adapter.capture_queries(include_schema: true, include_transactions: true) do
        expect { model.update!(1, name: "new") }.to raise_error(ValueRecord::ConfigurationError, /transaction/)
        expect { model.update!(row.with(name: "new")) }.to raise_error(ValueRecord::ConfigurationError, /transaction/)
        expect { model.delete!(1) }.to raise_error(ValueRecord::ConfigurationError, /transaction/)
        expect { model.delete!(row) }.to raise_error(ValueRecord::ConfigurationError, /transaction/)
      end
      expect(queries.events).to be_empty
    end

    it "allows updates and deletes on a unique key" do
      @connection.exec("CREATE TEMP TABLE guard_rows (id integer PRIMARY KEY, name text)")
      @connection.exec("INSERT INTO guard_rows VALUES (1, 'a')")
      expect(model.update!(1, name: "new").name).to eq("new")
      expect(model.delete!(1).name).to eq("new")
    end
  end

  it "increments the integer version when snapshots expose it as a string" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE guard_rows (id integer PRIMARY KEY, name text, lock_version bigint NOT NULL);
      INSERT INTO guard_rows VALUES (1, 'a', 3);
    SQL
    caster = Object.new
    def caster.cast(value) = value.to_s
    model.attribute_types = {lock_version: caster}
    model.optimistic_locking

    original = model.take
    expect(original.lock_version).to eq("3")
    saved = model.update!(original.with(name: "b"))
    expect(saved.lock_version).to eq("4")
    expect { model.update!(original.with(name: "stale")) }.to raise_error(ValueRecord::StaleRecordError)
    patched = model.update!(1, name: "c")
    expect(patched.lock_version).to eq("5")
    expect { model.delete!(saved) }.to raise_error(ValueRecord::StaleRecordError)
    expect(model.delete!(patched).lock_version).to eq("5")
  end

  it "protects the new primary key on fresh and previously edited snapshots after reload" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE guard_rows (id integer PRIMARY KEY, code integer NOT NULL);
      INSERT INTO guard_rows VALUES (1, 2);
    SQL
    edited = model.take.with(code: 9)
    @connection.exec("ALTER TABLE guard_rows DROP CONSTRAINT guard_rows_pkey, ADD PRIMARY KEY (code)")
    model.schema_cache.reload(:guard_rows)

    queries = @adapter.capture_queries(include_schema: true, include_transactions: true) do
      expect { model.update!(edited) }.to raise_error(ValueRecord::ImmutablePrimaryKeyError, /:code/)
    end
    expect(queries.events).to be_empty

    fresh = model.take
    expect(model.primary_key).to eq(:code)
    expect { fresh.with(code: 9) }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
  end
end
