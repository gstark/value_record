# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Persistence, "write safeguards" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  let(:model) do
    klass = Class.new(ValueRecord::Record)
    klass.table_name = :items
    klass.adapter = @adapter
    klass
  end

  context "with an execute-only adapter" do
    before do
      @connection.exec("CREATE TEMP TABLE items (id integer PRIMARY KEY, label text)")
      adapter = Object.new
      adapter.define_singleton_method(:execute, @adapter.method(:execute).to_proc)
      model.adapter = adapter
      model.schema_cache = @adapter.default_schema_cache
    end

    let(:rows) { [{id: 1, label: "a"}, {id: 2, label: "b"}] }

    it "requires transactions only for multiple insert batches" do
      expect { model.insert_all!(rows, batch_size: 1) }
        .to raise_error(ValueRecord::ConfigurationError, /multi-batch insert_all!.*#transaction/i)
      expect(model.insert_all!(rows, batch_size: 2).count).to eq(2)
    end

    it "requires transactions only for multiple upsert batches" do
      expect { model.upsert_all(rows, unique_by: :id, batch_size: 1) }
        .to raise_error(ValueRecord::ConfigurationError, /multi-batch upsert_all.*#transaction/i)
      expect(model.upsert_all(rows, unique_by: :id, batch_size: 2).count).to eq(2)
    end
  end

  it "distinguishes the excluded table from the proposed row on conflict" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE excluded (id integer PRIMARY KEY, label text, lock_version integer NOT NULL DEFAULT 0);
      INSERT INTO excluded VALUES (1, 'old', 7);
    SQL
    model.table_name = :excluded
    model.optimistic_locking
    result = model.upsert_all([{id: 1, label: "new"}], unique_by: :id, returning: :*)
    expect(result.rows.first).to have_attributes(label: "new", lock_version: 8)
  end

  it "rejects nullable locking columns for key and snapshot writes", :aggregate_failures do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE items (id integer PRIMARY KEY, label text, lock_version integer);
      INSERT INTO items VALUES (1, 'old', NULL);
    SQL
    model.optimistic_locking
    row = model.take
    error = ValueRecord::ConfigurationError
    message = /lock_version.*NOT NULL integer/
    expect { model.update!(1, label: "new") }.to raise_error(error, message)
    expect { model.update!(row.with(label: "new")) }.to raise_error(error, message)
    expect { model.delete!(row) }.to raise_error(error, message)
    expect(model.take.label).to eq("old")
    model.schema_cache.clear!
    expect { model.delete!(row) }.to raise_error(ArgumentError, /NOT NULL integer/)
  end

  it "reports suppressed inserts and lets an enclosing transaction roll back trigger effects" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE items (id integer PRIMARY KEY);
      CREATE TEMP TABLE attempts (id integer);
      CREATE FUNCTION pg_temp.suppress_item() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO attempts VALUES (NEW.id);
        RETURN NULL;
      END;
      $$;
      CREATE TRIGGER suppress_item BEFORE INSERT ON items
        FOR EACH ROW EXECUTE FUNCTION pg_temp.suppress_item();
    SQL

    message = /INSERT .* RETURNING \*.*got 0.*BEFORE INSERT.*may have committed.*transaction/
    expect { model.create!(id: 1) }.to raise_error(ValueRecord::StatementError, message)
    expect { @adapter.transaction { model.create!(id: 2) } }.to raise_error(ValueRecord::StatementError, message)
    expect(@connection.exec("SELECT id FROM attempts").values).to eq([["1"]])
  end
end
