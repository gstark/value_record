# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "JoinBuilder 63-byte alias truncation and Preloader citext matching (P1 #36-#37)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  it "truncates long repeated self-join aliases within PostgreSQL's 63-byte limit without collisions (P1 #36)" do
    long_table = "very_long_organizational_hierarchy_node_entries"
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE #{long_table} (
        id serial PRIMARY KEY,
        parent_id integer,
        label text NOT NULL
      )
    SQL
    @connection.exec(<<~SQL)
      INSERT INTO #{long_table} (id, parent_id, label) VALUES
        (1, NULL, 'root'),
        (2, 1, 'child'),
        (3, 2, 'grandchild'),
        (4, 3, 'leaf')
    SQL

    adapter = @adapter
    node_class = Class.new(ValueRecord::Record) do
      table_name long_table
      self.adapter = adapter
    end
    stub_const("LongHierarchyNode", node_class)
    node_class.belongs_to :parent_organization_node, class_name: "LongHierarchyNode", foreign_key: :parent_id

    relation = node_class.joins(parent_organization_node: {parent_organization_node: :parent_organization_node})
    aliases = relation.joins_values.map(&:effective_name)
    expect(aliases.uniq.size).to eq(3)
    expect(aliases.map(&:bytesize)).to all(be <= 63)

    rows = relation.to_a
    expect(rows.map(&:label)).to eq(["leaf"])
  end

  it "matches case-differing citext keys across has_many, belongs_to, and has_one preloads (P1 #37)" do
    @connection.exec("CREATE EXTENSION IF NOT EXISTS citext")
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE citext_accounts (
        id serial PRIMARY KEY,
        handle citext NOT NULL UNIQUE
      );
      CREATE TEMP TABLE citext_notes (
        id serial PRIMARY KEY,
        account_handle citext NOT NULL,
        body text NOT NULL
      );
      CREATE TEMP TABLE citext_profiles (
        id serial PRIMARY KEY,
        account_handle citext NOT NULL,
        bio text NOT NULL
      );
      INSERT INTO citext_accounts (handle) VALUES ('Alice@Example.com');
      INSERT INTO citext_notes (account_handle, body) VALUES ('alice@example.com', 'lower'), ('ALICE@EXAMPLE.COM', 'upper');
      INSERT INTO citext_profiles (account_handle, bio) VALUES ('ALICE@example.com', 'hi');
    SQL

    adapter = @adapter
    account_class = Class.new(ValueRecord::Record) do
      table_name :citext_accounts
      self.adapter = adapter
    end
    note_class = Class.new(ValueRecord::Record) do
      table_name :citext_notes
      self.adapter = adapter
    end
    profile_class = Class.new(ValueRecord::Record) do
      table_name :citext_profiles
      self.adapter = adapter
    end

    stub_const("CitextAccount", account_class)
    stub_const("CitextNote", note_class)
    stub_const("CitextProfile", profile_class)

    account_class.has_many :notes, class_name: "CitextNote", primary_key: :handle, foreign_key: :account_handle
    account_class.has_one :profile, class_name: "CitextProfile", primary_key: :handle, foreign_key: :account_handle
    note_class.belongs_to :account, class_name: "CitextAccount", primary_key: :handle, foreign_key: :account_handle

    accounts = account_class.preload(:notes, :profile).to_a
    expect(accounts.size).to eq(1)
    expect(accounts.first.association(:notes).map(&:body)).to eq(%w[lower upper])
    expect(accounts.first.association(:profile).bio).to eq("hi")

    notes = note_class.preload(:account).order(:id).to_a
    expect(notes.map { |note| note.association(:account).handle }).to eq(["Alice@Example.com", "Alice@Example.com"])

    # Inserting a case-differing duplicate profile must raise AmbiguousHasOneError.
    @connection.exec("INSERT INTO citext_profiles (account_handle, bio) VALUES ('alice@example.com', 'dup')")
    expect { account_class.preload(:profile).to_a }.to raise_error(ValueRecord::Associations::AmbiguousHasOneError)
  end
end
