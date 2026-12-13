# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"
require "value_record/record"

RSpec.describe ValueRecord::Persistence, "upsert conflict resolution" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("CREATE TEMP TABLE items (code text, alt text, label text)")
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      @items = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying
        extend ValueRecord::Persistence
      end
      @items.table_name = :items
      @items.adapter = @adapter
      example.run
    end
  end

  it "recomputes writable columns after a named constraint moves to another key" do
    @connection.exec("ALTER TABLE items ADD CONSTRAINT uniq UNIQUE (code)")
    @items.upsert_all([{code: "old", alt: "key"}], unique_by: :uniq)
    @connection.exec("ALTER TABLE items DROP CONSTRAINT uniq, ADD CONSTRAINT uniq UNIQUE (alt)")

    result = @items.upsert_all([{code: "new", alt: "key"}], unique_by: :uniq, returning: :code)
    expect(result.rows).to eq([{code: "new"}])
  end

  let(:null_rows) { [{code: nil, label: "first"}, {code: nil, label: "second"}] }

  def roll_back_index
    @adapter.transaction(requires_new: true) do
      @connection.exec("CREATE UNIQUE INDEX transient ON items (code) NULLS NOT DISTINCT")
      @items.upsert_all(null_rows.first(1), unique_by: [:code])
      raise ValueRecord::Rollback
    end
  end

  it "discards index metadata after transaction rollback and caches committed indexes" do
    roll_back_index
    @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
    expect(@items.upsert_all(null_rows, unique_by: [:code]).count).to eq(2)
    capture = @adapter.capture_queries(include_schema: true) do
      @items.upsert_all(null_rows, unique_by: [:code])
    end
    expect(capture.schema_events).to be_empty
  end

  it "discards index metadata after savepoint rollback" do
    @adapter.transaction do
      roll_back_index
      @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
      expect(@items.upsert_all(null_rows, unique_by: [:code]).count).to eq(2)
    end
  end

  it "ignores warm committed metadata when the transaction changes NULL semantics" do
    @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
    @items.upsert_all(null_rows.first(1), unique_by: [:code])
    @adapter.transaction do
      @connection.exec("DROP INDEX ordinary")
      @connection.exec("CREATE UNIQUE INDEX replacement ON items (code) NULLS NOT DISTINCT")
      expect { @items.upsert_all(null_rows, unique_by: [:code], batch_size: 1) }
        .to raise_error(ArgumentError, /Duplicate conflict key/)
      raise ValueRecord::Rollback
    end
  end

  ['alt COLLATE "C"', "alt text_pattern_ops"].each do |key|
    it "rejects a non-default second index key (#{key}) by name and columns" do
      @connection.exec("CREATE UNIQUE INDEX special ON items (code, #{key})")
      [:special, [:code, :alt]].each do |target|
        expect { @items.upsert_all([{code: "x", alt: "y", label: "z"}], unique_by: target) }
          .to raise_error(ArgumentError, /non-default collation or operator class/i)
      end
    end
  end

  it "checks duplicate NULL keys across all inferred indexes before writing a batch" do
    @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
    @connection.exec("CREATE UNIQUE INDEX strict_key ON items (code) NULLS NOT DISTINCT")
    expect { @items.upsert_all(null_rows, unique_by: [:code], batch_size: 1) }
      .to raise_error(ArgumentError, /Duplicate conflict key/)
    expect(@connection.exec("SELECT * FROM items").ntuples).to eq(0)
  end

  it "rejects standalone names when inferred siblings disagree on NULL semantics" do
    @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
    @connection.exec("CREATE UNIQUE INDEX strict_key ON items (code) NULLS NOT DISTINCT")
    [:ordinary, :strict_key].each do |name|
      expect { @items.upsert_all(null_rows.first(1), unique_by: name) }
        .to raise_error(ArgumentError, /Ambiguous unique_by.*NULL/)
    end
  end

  it "keeps named constraint semantics independent of sibling indexes" do
    @connection.exec("ALTER TABLE items ADD CONSTRAINT ordinary UNIQUE (code)")
    @connection.exec("CREATE UNIQUE INDEX strict_key ON items (code) NULLS NOT DISTINCT")
    expect { @items.upsert_all(null_rows, unique_by: :ordinary) }
      .to raise_error(ValueRecord::UniqueViolation)
  end

  it "rejects bare inference when a default index also has a non-default sibling" do
    @connection.exec("CREATE UNIQUE INDEX ordinary ON items (code)")
    @connection.exec("CREATE UNIQUE INDEX special ON items (code text_pattern_ops)")
    [:ordinary, [:code]].each do |target|
      expect { @items.upsert_all(null_rows.first(1), unique_by: target) }
        .to raise_error(ArgumentError, /non-default collation or operator class/i)
    end
  end

  it "refreshes a stale named constraint after the batch transaction rolls back" do
    @connection.exec("ALTER TABLE items ADD CONSTRAINT uniq UNIQUE (code)")
    @items.upsert_all([{code: "old", alt: "key"}], unique_by: :uniq)
    @connection.exec("ALTER TABLE items DROP CONSTRAINT uniq, ADD CONSTRAINT uniq UNIQUE (alt)")

    rows = [{code: "new", alt: "key"}, {code: "other", alt: "other"}]
    result = @items.upsert_all(rows, unique_by: :uniq, returning: :code, batch_size: 1)
    expect(result.rows).to eq([{code: "new"}, {code: "other"}])
  end
end
