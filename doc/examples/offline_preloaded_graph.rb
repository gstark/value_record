# frozen_string_literal: true

# Self-contained end-to-end proof that preloaded ValueRecord graphs work
# completely offline and that updating a parent writes only changed parent fields.
#
# Run with the local PostgreSQL test database:
#   VALUE_RECORD_TEST_DB=value_record_test bundle exec ruby -Ilib -Ispec doc/examples/offline_preloaded_graph.rb
#
# Or against a specific PostgreSQL URL:
#   DATABASE_URL=postgres://localhost/value_record_test bundle exec ruby -Ilib doc/examples/offline_preloaded_graph.rb

require "value_record"

class Company < ValueRecord::Record
  has_many :users

  def roster_summary
    members = association(:users).map do |user|
      "#{user.full_name} (#{user.association(:posts).size})"
    end
    "#{name}: #{members.empty? ? "none" : members.join(", ")}"
  end
end

class User < ValueRecord::Record
  optimistic_locking true
  belongs_to :company
  has_many :posts
  has_many :unloaded_posts, class_name: "Post", foreign_key: :user_id

  def full_name
    "#{first_name} #{last_name}"
  end

  def display_summary
    org = association(:company)&.name || "Independent"
    "#{full_name} @ #{org} (#{association(:posts).size} posts)"
  end
end

class Post < ValueRecord::Record
  belongs_to :user
end

module OfflinePreloadedGraphExample
  class AssertionError < StandardError
  end

  FORBIDDEN_FEATURES = %w[
    rails active_record activerecord active_model activemodel active_support activesupport sequel
  ].freeze

  FORBIDDEN_CONSTANTS = %i[
    ActiveRecord ActiveModel ActiveSupport Rails Sequel
  ].freeze

  FORBIDDEN_INSTANCE_METHODS = %i[
    save save! update update! delete delete! destroy destroy! reload
    before_save after_save before_update after_update before_destroy after_destroy
    valid? invalid? validate errors
  ].freeze

  MODELS = [Company, User, Post].freeze

  StepStat = Data.define(:label, :app, :schema, :tx) do
    def total
      app + schema + tx
    end
  end

  module_function

  def assert(condition, message)
    raise AssertionError, message unless condition
  end

  def assert_equal(expected, actual, label)
    return if expected == actual

    raise AssertionError, "#{label}: expected #{expected.inspect}, got #{actual.inspect}"
  end

  def assert_raises(error_class, label)
    yield
    raise AssertionError, "#{label}: expected #{error_class} to be raised, nothing raised"
  rescue error_class => error
    error
  end

  def assert_no_forbidden_dependencies!(check_pg: false)
    if check_pg
      assert(!defined?(PG), "Expected PG to remain unloaded before connecting")
      assert($LOADED_FEATURES.none? { |path| path.end_with?("/pg.rb") }, "Expected pg.rb not to be loaded before connecting")
    end

    FORBIDDEN_CONSTANTS.each do |const_name|
      assert(!Object.const_defined?(const_name, false), "Unexpected constant defined: #{const_name}")
    end

    leaked = $LOADED_FEATURES.select do |path|
      FORBIDDEN_FEATURES.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
    end
    assert(leaked.empty?, "Unexpected features loaded: #{leaked.inspect}")
  end

  def build_pooled_adapter(opened_connections)
    if ENV["DATABASE_URL"] && !ENV["DATABASE_URL"].empty?
      config = ValueRecord::Config.new(url: ENV["DATABASE_URL"], pool_size: 1)
      connector = lambda do |cfg|
        require "pg"
        conn = PG.connect(cfg.to_pg_params)
        conn.exec("SET TIME ZONE 'UTC'")
        opened_connections << conn
        conn
      end
      return ValueRecord::Adapter.from_config(config, connector:)
    end

    begin
      require "support/test_database"
      config = if ENV["VALUE_RECORD_TEST_DATABASE_URL"] && !ENV["VALUE_RECORD_TEST_DATABASE_URL"].empty?
        ValueRecord::Config.new(url: ENV["VALUE_RECORD_TEST_DATABASE_URL"], pool_size: 1)
      else
        ValueRecord::Config.new(dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test"), pool_size: 1)
      end
      connector = lambda do |_|
        conn = TestSupport::TestDatabase.connect
        opened_connections << conn
        conn
      end
      ValueRecord::Adapter.from_config(config, connector:)
    rescue LoadError
      dbname = ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")
      config = ValueRecord::Config.new(dbname:, pool_size: 1)
      connector = lambda do |cfg|
        require "pg"
        conn = PG.connect(cfg.to_pg_params)
        conn.exec("SET TIME ZONE 'UTC'")
        opened_connections << conn
        conn
      end
      ValueRecord::Adapter.from_config(config, connector:)
    end
  end

  def prepare_database!(adapter)
    if ENV["DATABASE_URL"] && !ENV["DATABASE_URL"].empty?
      ensure_schema_and_seed!(adapter)
      return
    end

    begin
      require "support/fixtures"
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }
    rescue LoadError
      ensure_schema_and_seed!(adapter)
    end
  end

  def ensure_schema_and_seed!(adapter)
    adapter.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS companies (
        id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
        name text NOT NULL,
        slug text NOT NULL UNIQUE,
        industry text,
        active boolean NOT NULL DEFAULT true,
        created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
        updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
      )
    SQL
    adapter.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS users (
        id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
        company_id bigint REFERENCES companies(id),
        first_name text NOT NULL,
        last_name text NOT NULL,
        email text UNIQUE,
        active boolean NOT NULL DEFAULT true,
        lock_version integer NOT NULL DEFAULT 0,
        bio text,
        created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
        updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
      )
    SQL
    adapter.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS posts (
        id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
        user_id bigint NOT NULL REFERENCES users(id),
        title text NOT NULL,
        body text,
        published boolean NOT NULL DEFAULT false,
        published_at timestamptz,
        lock_version integer NOT NULL DEFAULT 0,
        created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
        updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
      )
    SQL
    adapter.execute("TRUNCATE TABLE posts, users, companies RESTART IDENTITY CASCADE")
    adapter.execute(<<~SQL)
      INSERT INTO companies (id, name, slug, industry, active) VALUES
        (1, 'North Press', 'north-press', 'Publishing', true),
        (2, 'Oak Studio', 'oak-studio', 'Design', true),
        (3, 'Field Labs', 'field-labs', NULL, false)
    SQL
    adapter.execute(<<~SQL)
      INSERT INTO users (id, company_id, first_name, last_name, email, active, lock_version, bio) VALUES
        (42, 1, 'Sam', 'Rivera', 'sam@example.com', true, 0, 'Editor'),
        (43, 1, 'Alex', 'Lee', 'alex@example.com', true, 2, NULL),
        (44, 2, 'Alex', 'Lee', 'lee@example.com', false, 0, 'Designer'),
        (45, 2, 'Ari', 'Patel', NULL, true, 1, 'Illustrator'),
        (46, NULL, 'Jo', 'Kim', 'jo@example.com', true, 0, NULL)
    SQL
    adapter.execute(<<~SQL)
      INSERT INTO posts (id, user_id, title, body, published, lock_version) VALUES
        (1, 42, 'News', 'First edition', true, 2),
        (2, 42, 'Draft', NULL, false, 0),
        (3, 43, 'News', 'Second edition', true, 1),
        (4, 44, 'Notes', 'In progress', false, 0)
    SQL
  end

  def bind_adapter(adapter)
    MODELS.each { |model| model.adapter = adapter }
  end

  def snapshot_table(adapter, table)
    adapter.execute("SELECT * FROM #{adapter.quote_ident(table)} ORDER BY id ASC").rows
  end

  def record_step(stats, adapter, label, &block)
    capture = adapter.capture_queries(include_schema: true, include_transactions: true, &block)
    stats << StepStat.new(
      label:,
      app: capture.application_events.size,
      schema: capture.schema_events.size,
      tx: capture.transaction_events.size
    )
    capture
  end

  def run!
    assert_no_forbidden_dependencies!(check_pg: true)

    first_connections = []
    second_connections = []
    stats = []

    # Phase 1: Connect, preload nested graphs in bounded batched queries, then close & detach.
    read_adapter = build_pooled_adapter(first_connections)
    prepare_database!(read_adapter)
    bind_adapter(read_adapter)

    users_capture = record_step(stats, read_adapter, "Preload User graph") do
      User.includes(:company, posts: :user).order(:id).to_a
    end
    users = users_capture.result
    assert_equal(4, users_capture.application_events.size, "users graph application SQL count")
    assert_equal(3, users_capture.schema_events.size, "initial schema SQL count across 3 tables")
    assert_equal(0, users_capture.transaction_events.size, "users graph transaction count")

    companies_capture = record_step(stats, read_adapter, "Preload Company graph") do
      Company.includes(users: :posts).order(:id).to_a
    end
    companies = companies_capture.result
    assert_equal(3, companies_capture.application_events.size, "companies graph application SQL count")
    assert_equal(0, companies_capture.schema_events.size, "companies graph reuses Schema::Cache")

    read_adapter.close
    assert(read_adapter.closed?, "read_adapter must be closed before offline phase")
    assert(!first_connections.empty? && first_connections.all?(&:finished?), "all PG connections must be closed")
    assert_raises(ValueRecord::ConnectionClosedError, "closed pool rejects queries") { User.first }

    bind_adapter(nil)
    assert_raises(ValueRecord::ConfigurationError, "detached model rejects queries") { User.first }

    # Phase 2: Completely offline traversal, domain logic, inspect, edits, and error checks.
    sam = users.fetch(0)
    alex = users.fetch(1)
    ari = users.fetch(3)
    jo = users.fetch(4)

    assert_equal("Sam Rivera", sam.full_name, "offline User#full_name")
    assert_equal("Sam Rivera @ North Press (2 posts)", sam.display_summary, "offline User#display_summary")
    assert_equal("North Press", sam.association(:company).name, "offline belongs_to")
    assert_equal([1, 2], sam.association(:posts).map(&:id), "offline has_many")
    assert_equal([42, 42], sam.association(:posts).map { |post| post.association(:user).id }, "offline nested belongs_to")

    assert_equal("Oak Studio", ari.association(:company).name, "offline Ari company")
    assert(ari.association_loaded?(:posts), "offline Ari posts loaded")
    assert_equal([], ari.association(:posts), "offline Ari empty posts")
    assert(ari.association(:posts).frozen?, "offline Ari empty posts frozen")

    assert(jo.association_loaded?(:company) && jo.association(:company).nil?, "offline Jo nil belongs_to")
    assert(jo.association_loaded?(:posts) && jo.association(:posts) == [], "offline Jo empty posts")
    assert(jo.association(:posts).frozen?, "offline Jo empty posts frozen")
    assert_equal("Jo Kim @ Independent (0 posts)", jo.display_summary, "offline Jo display_summary")

    assert_equal("North Press: Sam Rivera (2), Alex Lee (1)", companies.fetch(0).roster_summary, "offline Company#roster_summary")
    assert_equal("Field Labs: none", companies.fetch(2).roster_summary, "offline empty Company#roster_summary")

    assert(sam.inspect.include?("loaded_associations=[:company, :posts]"), "concise inspect on circular graph")
    assert(sam.association(:posts).first.inspect.include?("loaded_associations=[:user]"), "concise post inspect")

    assert(!sam.association_loaded?(:unloaded_posts), "unloaded association reports false")
    assert_raises(ValueRecord::Associations::AssociationNotLoadedError, "unloaded association raises offline") do
      sam.association(:unloaded_posts)
    end
    assert_raises(ValueRecord::Associations::AssociationNotLoadedError, "unloaded reverse association raises offline") do
      sam.association(:company).association(:users)
    end

    edited = sam.with(first_name: "Samuel").with(bio: "Offline edit")
    assert_equal({first_name: ["Sam", "Samuel"], bio: ["Editor", "Offline edit"]}, edited.changes, "offline changes")
    assert(edited.association_loaded?(:company) && edited.association_loaded?(:posts), "non-key edits preserve loaded associations")
    assert_equal("Samuel Rivera @ North Press (2 posts)", edited.display_summary, "offline edited display_summary")
    assert_equal("Sam", sam.first_name, "original record untouched")

    reassigned = alex.with(company_id: 2)
    assert_equal({company_id: [1, 2]}, reassigned.changes, "offline FK change tracked")
    assert(!reassigned.association_loaded?(:company), "FK edit invalidates belongs_to")
    assert_raises(ValueRecord::Associations::AssociationNotLoadedError, "invalidated belongs_to raises") do
      reassigned.association(:company)
    end
    assert(reassigned.association_loaded?(:posts), "FK edit preserves unrelated has_many")
    assert_equal([3], reassigned.association(:posts).map(&:id), "preserved posts intact")

    assert_raises(FrozenError, "deeply frozen string attribute") { sam.first_name << "!" }
    assert_raises(FrozenError, "deeply frozen association collection") { sam.association(:posts) << sam.association(:posts).first }
    FORBIDDEN_INSTANCE_METHODS.each do |method_name|
      assert(!sam.respond_to?(method_name), "User instance must not respond to ##{method_name}")
    end

    stats << StepStat.new(label: "Offline graph work & edits", app: 0, schema: 0, tx: 0)

    # Phase 3: Reconnect with a brand new adapter and update ONLY changed parent fields.
    write_adapter = build_pooled_adapter(second_connections)
    bind_adapter(write_adapter)

    companies_before = snapshot_table(write_adapter, "companies")
    posts_before = snapshot_table(write_adapter, "posts")

    update_capture = record_step(stats, write_adapter, "Parent-only User.update! (non-key)") do
      User.update!(edited)
    end
    saved = update_capture.result
    assert_equal(1, update_capture.application_events.size, "single parent UPDATE statement")
    assert_equal(1, update_capture.schema_events.size, "fresh adapter introspects only users")
    assert_equal(0, update_capture.transaction_events.size, "no extra transaction wrapper")
    assert_equal(
      'UPDATE "users" SET "first_name" = $1, "bio" = $2, "lock_version" = $3 ' \
      'WHERE "users"."id" = $4 AND "users"."lock_version" = $5 RETURNING *',
      update_capture.application_events.first.sql,
      "exact parent-only UPDATE SQL"
    )
    assert(saved.frozen? && saved.persisted? && saved.changes.empty?, "saved parent is clean and frozen")
    assert_equal(1, saved.lock_version, "optimistic lock_version incremented")
    assert_equal({}, saved.loaded_associations, "written snapshot clears stale loaded associations")

    fk_capture = record_step(stats, write_adapter, "Parent-only User.update! (FK)") do
      User.update!(reassigned)
    end
    saved_alex = fk_capture.result
    assert_equal(1, fk_capture.application_events.size, "single FK UPDATE statement")
    assert_equal(0, fk_capture.schema_events.size, "FK update reuses write_adapter Schema::Cache")
    assert_equal(
      'UPDATE "users" SET "company_id" = $1, "lock_version" = $2 ' \
      'WHERE "users"."id" = $3 AND "users"."lock_version" = $4 RETURNING *',
      fk_capture.application_events.first.sql,
      "exact FK-only UPDATE SQL"
    )
    assert_equal(2, saved_alex.company_id, "updated company_id")
    assert_equal(3, saved_alex.lock_version, "incremented Alex lock_version")

    assert_equal(companies_before, snapshot_table(write_adapter, "companies"), "companies rows byte-for-byte unchanged")
    assert_equal(posts_before, snapshot_table(write_adapter, "posts"), "posts rows byte-for-byte unchanged")
    assert_no_forbidden_dependencies!(check_pg: false)

    print_summary(stats)
  ensure
    bind_adapter(nil)
    read_adapter&.close
    write_adapter&.close
  end

  def print_summary(stats)
    puts "ValueRecord Offline Preloaded Graph Statement Summary"
    puts "Step                                    App Schema    Tx Total"
    puts "-" * 62
    stats.each do |stat|
      puts format("%-37s %5d %6d %5d %5d", stat.label, stat.app, stat.schema, stat.tx, stat.total)
    end
    puts "-" * 62
    total_app = stats.sum(&:app)
    total_schema = stats.sum(&:schema)
    total_tx = stats.sum(&:tx)
    total_all = stats.sum(&:total)
    puts format("%-37s %5d %6d %5d %5d", "Total", total_app, total_schema, total_tx, total_all)
    puts "Totals (app: #{total_app}, schema: #{total_schema}, tx: #{total_tx}, total: #{total_all})"
    puts "Offline preloaded graph verified: OK"
  end
end

OfflinePreloadedGraphExample.run! if __FILE__ == $PROGRAM_NAME
