# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/schema"

RSpec.describe ValueRecord::Schema::Introspector do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:introspector) { described_class.new(adapter) }

  before(:context) { TestSupport::TestDatabase.setup! }

  before { connection.exec("BEGIN") }

  after do
    connection.exec("ROLLBACK")
    connection.close
  end

  it "reads each fixture table in definition order with PostgreSQL types, defaults and keys" do
    id = [:id, "bigint", "int8", 20, false, nil, :by_default]
    active = [:active, "boolean", "bool", 16, false, "true", nil]
    lock_version = [:lock_version, "integer", "int4", 23, false, "0", nil]
    timestamps = [:created_at, :updated_at].map do |name|
      [name, "timestamp with time zone", "timestamptz", 1184, false, "CURRENT_TIMESTAMP", nil]
    end
    fixtures = {
      "companies" => [
        id,
        [:name, "text", "text", 25, false, nil, nil],
        [:slug, "text", "text", 25, false, nil, nil],
        [:industry, "text", "text", 25, true, nil, nil],
        active,
        *timestamps
      ],
      "users" => [
        id,
        [:company_id, "bigint", "int8", 20, true, nil, nil],
        [:first_name, "text", "text", 25, false, nil, nil],
        [:last_name, "text", "text", 25, false, nil, nil],
        [:email, "text", "text", 25, true, nil, nil],
        active,
        lock_version,
        [:bio, "text", "text", 25, true, nil, nil],
        *timestamps
      ],
      "posts" => [
        id,
        [:user_id, "bigint", "int8", 20, false, nil, nil],
        [:title, "text", "text", 25, false, nil, nil],
        [:body, "text", "text", 25, true, nil, nil],
        [:published, "boolean", "bool", 16, false, "false", nil],
        [:published_at, "timestamp with time zone", "timestamptz", 1184, true, nil, nil],
        lock_version,
        *timestamps
      ]
    }

    fixtures.each do |name, expected|
      table = introspector.inspect_table(name)
      expect(table).to have_attributes(schema: "public", name:, relation_kind: :table, primary_key: :id)
      expect(table).not_to be_view
      expect(table.column_names).to eq(expected.map(&:first))
      expect(table.columns.map(&:position)).to eq((1..expected.size).to_a)
      expect(table.columns.select(&:primary_key?).map(&:name)).to eq([:id])
      expect(table.columns).to all(have_attributes(type_modifier: -1, generated: nil, generated_sql: nil))
      actual = table.columns.map do |column|
        [column.name, column.sql_type, column.type_name, column.oid, column.nullable?, column.default_sql, column.identity]
      end
      expect(actual).to eq(expected)
    end
  end

  it "distinguishes UUID defaults, always identity and stored generated expressions" do
    adapter.execute(<<~SQL)
      CREATE TABLE people (
        id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
        sequence_number bigint GENERATED ALWAYS AS IDENTITY,
        first_name text, last_name text,
        full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED
      )
    SQL

    table = introspector.inspect_table("people")
    expect(table.primary_key).to eq(:id)
    id = table.column!(:id)
    expect(id).to have_attributes(sql_type: "uuid", type_name: "uuid", oid: 2950, default_sql: "gen_random_uuid()")
    expect(id.has_default?).to be(true)
    expect(id).not_to be_identity
    expect(id).not_to be_generated
    sequence = table.column("sequence_number")
    expect(sequence).to have_attributes(identity: :always, default_sql: nil, generated_sql: nil)
    expect(sequence).to be_identity
    expect(sequence.has_default?).to be(true)
    full_name = table.column!(:full_name)
    expect(full_name).to have_attributes(generated: :stored, default_sql: nil, identity: nil)
    expect(full_name.generated_sql).to eq("((first_name || ' '::text) || last_name)").and be_frozen
    expect(full_name).to be_generated
    expect(full_name.has_default?).to be(true)
    expect(table.column!(:first_name).has_default?).to be(false)
    expect(table.column(:missing)).to be_nil
    expect { table.column!("missing") }.to raise_error(KeyError)
  end

  it "scopes duplicate table names to the requested schema or current schema" do
    connection.exec(<<~SQL)
      CREATE SCHEMA schema_a;
      CREATE SCHEMA schema_b;
      CREATE TABLE schema_a.items (alpha_code text PRIMARY KEY);
      CREATE TABLE schema_b.items (beta_code integer PRIMARY KEY);
      SET LOCAL search_path TO schema_b, schema_a;
    SQL
    configured = described_class.new(adapter, default_schema: "schema_a")
    expect(configured.inspect_table("items")).to have_attributes(
      qualified_name: "schema_a.items", column_names: [:alpha_code], primary_key: :alpha_code
    )
    expected = configured.inspect_table("items", schema: "schema_b")
    expect(expected).to have_attributes(
      qualified_name: "schema_b.items", column_names: [:beta_code], primary_key: :beta_code
    )
    expect(configured.inspect_table("schema_b.items")).to eq(expected)
    expect(introspector.inspect_table("items")).to eq(expected)
  end

  it "rejects empty or malformed qualified names" do
    ["", ".items", "public.", "public..items", "db.public.items"].each do |name|
      expect { introspector.inspect_table(name) }.to raise_error(ArgumentError)
    end
    expect { introspector.inspect_table("items", schema: "") }.to raise_error(ArgumentError)
  end

  it "reads a view without a key and accepts an explicit key" do
    adapter.execute("CREATE VIEW active_users_view AS SELECT id, email FROM users WHERE active")
    view = introspector.inspect_table("active_users_view")
    expect(view).to be_view
    expect(view).to have_attributes(relation_kind: :view, primary_key: nil, column_names: [:id, :email])
    expect(view.columns).to all(have_attributes(nullable: true, identity: nil, default_sql: nil, primary_key: false))
    expect(view.column!(:id)).to have_attributes(sql_type: "bigint", oid: 20)
    expect(view.column!(:email)).to have_attributes(sql_type: "text", oid: 25)

    keyed = introspector.inspect_table("active_users_view", primary_key: :id)
    expect(keyed.primary_key).to eq(:id)
    expect(keyed.column!(:id)).to be_primary_key
    expect(keyed.column!(:email)).not_to be_primary_key
  end

  it "rejects a primary key that is absent from the view" do
    adapter.execute("CREATE VIEW active_users_view AS SELECT id FROM users WHERE active")
    expect { introspector.inspect_table("active_users_view", primary_key: :missing) }
      .to raise_error(ValueRecord::Schema::InvalidPrimaryKeyError, /missing.*public\.active_users_view/)
  end

  it "reports unsupported composite keys in constraint order" do
    adapter.execute("CREATE TABLE memberships (user_id int, org_id int, PRIMARY KEY (org_id, user_id))")
    expect { introspector.inspect_table("memberships") }
      .to raise_error(ValueRecord::Schema::CompositePrimaryKeyError,
        'Composite primary keys are not supported for "public.memberships" (org_id, user_id)')
  end

  it "can disable key inference or select one named column on a composite key table" do
    adapter.execute("CREATE TABLE memberships (user_id int, org_id int, PRIMARY KEY (org_id, user_id))")
    keyless = introspector.inspect_table("memberships", primary_key: false)
    expect(keyless.primary_key).to be_nil
    expect(keyless.columns).to all(have_attributes(primary_key: false))

    keyed = introspector.inspect_table("memberships", primary_key: "user_id")
    expect(keyed.primary_key).to eq(:user_id)
    expect(keyed.columns.select(&:primary_key?).map(&:name)).to eq([:user_id])
  end

  it "identifies missing relations with the requested table and schema" do
    expect { introspector.inspect_table("missing") }
      .to raise_error(ValueRecord::Schema::TableNotFoundError, /missing/)
    expect { introspector.inspect_table("other_schema.users") }
      .to raise_error(ValueRecord::Schema::TableNotFoundError, /other_schema\.users/)
  end

  it "binds schema and table names as data, including SQL punctuation" do
    table = "users'; DROP TABLE users; --"
    schema = "public'; DROP TABLE users; --"
    expect(adapter).to receive(:execute).with(include("$1", "$2"), ["public", table], category: :schema, schema: true).and_call_original
    expect(adapter).to receive(:execute).with(include("$1", "$2"), [schema, "users"], category: :schema, schema: true).and_call_original

    expect { introspector.inspect_table(table, schema: "public") }
      .to raise_error(ValueRecord::Schema::TableNotFoundError)
    expect { introspector.inspect_table("users", schema:) }
      .to raise_error(ValueRecord::Schema::TableNotFoundError)
    expect(connection.exec("SELECT id FROM users LIMIT 0").fields).to eq(["id"])
  end

  it "keeps metadata immutable even when callers supply mutable values" do
    table = introspector.inspect_table("users")
    expect(table).to be_frozen
    expect(table.column_names).to be_frozen
    expect(table.columns).to be_frozen
    expect(table.columns).to all(be_frozen)

    active = table.column!(:active)
    copy = active.with(sql_type: +"boolean", type_name: +"bool", default_sql: +"true", generated_sql: +"expr")
    expect([copy.sql_type, copy.type_name, copy.default_sql, copy.generated_sql]).to all(be_frozen)
    columns = [copy]
    other = table.with(schema: +"audit", name: +"items", columns:)
    expect([other.schema, other.name, other.columns]).to all(be_frozen)
    columns.clear
    expect(other.columns).to eq([copy])
  end

  it "preserves empty tables and skips dropped columns without renumbering positions" do
    adapter.execute("CREATE TABLE inventory (obsolete text)")
    adapter.execute("ALTER TABLE inventory DROP COLUMN obsolete")
    expect(introspector.inspect_table("inventory")).to have_attributes(columns: [], primary_key: nil)

    adapter.execute("ALTER TABLE inventory ADD COLUMN price numeric(10,2), ADD COLUMN tags text[]")
    table = introspector.inspect_table("inventory")
    expect(table.column_names).to eq([:price, :tags])
    expect(table.column!(:price)).to have_attributes(position: 2, sql_type: "numeric(10,2)", type_modifier: 655366)
    expect(table.column!(:tags)).to have_attributes(position: 3, sql_type: "text[]", type_name: "_text")
  end
end
