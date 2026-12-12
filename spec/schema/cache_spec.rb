# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/schema"

RSpec.describe ValueRecord::Schema::Cache do
  def with_test_adapter
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      begin
        yield ValueRecord::Adapter.from_connection(connection), connection
      ensure
        connection.exec("ROLLBACK")
      end
    end
  end

  def counting_adapter_for(adapter)
    count = 0
    Class.new do
      define_method(:execute) do |sql, binds = [], **kwargs|
        count += 1
        adapter.execute(sql, binds, **kwargs)
      end

      define_method(:query_count) { count }
    end.new
  end

  def wait_until_sleeping(thread)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    Thread.pass until thread.status == "sleep" || !thread.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  it "performs zero catalog I/O on construction and cold cached? checks" do
    adapter = instance_double(ValueRecord::Adapter)
    introspector = instance_double(ValueRecord::Schema::Introspector)

    expect(adapter).not_to receive(:execute)
    expect(adapter).not_to receive(:with_connection)
    expect(introspector).not_to receive(:inspect_table)

    direct_cache = described_class.new(introspector)
    adapter_cache = described_class.for_adapter(adapter)

    expect(direct_cache.size).to eq(0)
    expect(direct_cache.cached?("users")).to be(false)
    expect(adapter_cache.size).to eq(0)
    expect(adapter_cache.cached?("users")).to be(false)
  end

  it "runs one catalog query on a cold fetch and zero queries on warm fetches" do
    with_test_adapter do |adapter|
      counting_adapter = counting_adapter_for(adapter)
      cache = described_class.for_adapter(counting_adapter)

      first = cache.fetch("users")
      expect(counting_adapter.query_count).to eq(1)
      expect(first).to be_a(ValueRecord::Schema::TableMetadata).and be_frozen
      expect(first).to have_attributes(schema: "public", name: "users", primary_key: :id)
      expect(cache.cached?("users")).to be(true)
      expect(cache.size).to eq(1)

      second = cache.fetch("users")
      third = cache.fetch(:users)
      expect(counting_adapter.query_count).to eq(1)
      expect(second).to equal(first)
      expect(third).to equal(first)
    end
  end

  it "shares entries for equivalent schema-qualified names and isolates different schemas" do
    with_test_adapter do |adapter, connection|
      connection.exec(<<~SQL)
        CREATE SCHEMA schema_a;
        CREATE SCHEMA schema_b;
        CREATE TABLE schema_a.items (alpha_code text PRIMARY KEY);
        CREATE TABLE schema_b.items (beta_code integer PRIMARY KEY);
      SQL

      counting_adapter = counting_adapter_for(adapter)
      cache = described_class.for_adapter(counting_adapter)
      from_qualified = cache.fetch("schema_a.items")
      from_explicit = cache.fetch("items", schema: "schema_a")
      other_schema = cache.fetch("schema_b.items")

      expect(counting_adapter.query_count).to eq(2)
      expect(from_explicit).to equal(from_qualified)
      expect(from_qualified).to have_attributes(qualified_name: "schema_a.items", column_names: [:alpha_code])
      expect(other_schema).to have_attributes(qualified_name: "schema_b.items", column_names: [:beta_code])
      expect(cache.size).to eq(2)

      default_counting_adapter = counting_adapter_for(adapter)
      default_cache = described_class.for_adapter(default_counting_adapter, default_schema: "public")
      public_qualified = default_cache.fetch("public.users")
      public_unqualified = default_cache.fetch("users")

      expect(default_counting_adapter.query_count).to eq(1)
      expect(public_unqualified).to equal(public_qualified)
      expect(default_cache.size).to eq(1)

      ["", ".items", "public.", "public..items", "db.public.items"].each do |bad_name|
        expect { cache.fetch(bad_name) }.to raise_error(ArgumentError)
      end
      expect { cache.fetch("items", schema: "") }.to raise_error(ArgumentError)
      expect(counting_adapter.query_count).to eq(2)
    end
  end

  it "keys cache entries by normalized primary_key overrides" do
    with_test_adapter do |adapter, connection|
      connection.exec("CREATE VIEW active_users_view AS SELECT id, email FROM users WHERE active")

      counting_adapter = counting_adapter_for(adapter)
      cache = described_class.for_adapter(counting_adapter)
      inferred = cache.fetch("active_users_view")
      disabled = cache.fetch("active_users_view", primary_key: false)
      by_symbol = cache.fetch("active_users_view", primary_key: :id)
      by_string = cache.fetch("active_users_view", primary_key: "id")

      expect(counting_adapter.query_count).to eq(3)
      expect(inferred.primary_key).to be_nil
      expect(disabled.primary_key).to be_nil
      expect(disabled).not_to equal(inferred)
      expect(by_string).to equal(by_symbol)
      expect(by_symbol.primary_key).to eq(:id)
      expect(cache.size).to eq(3)
    end
  end

  it "coalesces concurrent cold fetches for the same table without blocking other tables" do
    users_metadata = ValueRecord::Schema::TableMetadata.new(
      schema: "public", name: "users", relation_kind: :table, columns: [], primary_key: nil
    )
    posts_metadata = ValueRecord::Schema::TableMetadata.new(
      schema: "public", name: "posts", relation_kind: :table, columns: [], primary_key: nil
    )

    users_started = Queue.new
    release_users = Queue.new
    calls_mutex = Mutex.new
    calls = Hash.new(0)

    introspector = Class.new do
      define_method(:inspect_table) do |table_name, **|
        call_number = calls_mutex.synchronize { calls[table_name] += 1 }
        if table_name == "users"
          if call_number == 1
            users_started << :started
            release_users.pop
          end
          users_metadata
        else
          posts_metadata
        end
      end
    end.new

    cache = described_class.new(introspector)

    thread_one = Thread.new { cache.fetch("users") }
    expect(users_started.pop).to eq(:started)

    thread_two_ready = Queue.new
    thread_two = Thread.new do
      thread_two_ready << :ready
      cache.fetch("users")
    end
    thread_two_ready.pop
    wait_until_sleeping(thread_two)

    posts_result = Thread.new { cache.fetch("posts") }.value
    expect(posts_result).to equal(posts_metadata)
    expect(thread_one).to be_alive

    release_users << :go
    result_one = thread_one.value
    result_two = thread_two.value

    expect(calls["users"]).to eq(1)
    expect(calls["posts"]).to eq(1)
    expect(result_one).to equal(users_metadata)
    expect(result_two).to equal(result_one)
    expect(result_one).to be_frozen
  end

  it "does not cache lookup errors or deadlock waiting threads and allows retries to succeed" do
    started = Queue.new
    release = Queue.new
    calls_mutex = Mutex.new
    calls = 0
    recovered_metadata = ValueRecord::Schema::TableMetadata.new(
      schema: "public", name: "late_table", relation_kind: :table, columns: [], primary_key: nil
    )

    introspector = Class.new do
      define_method(:inspect_table) do |_table_name, **|
        call_number = calls_mutex.synchronize { calls += 1 }
        if call_number == 1
          started << :started
          release.pop
          raise ValueRecord::Schema::TableNotFoundError, 'Table "late_table" not found'
        end

        recovered_metadata
      end
    end.new

    cache = described_class.new(introspector)

    thread_one = Thread.new do
      cache.fetch("late_table")
    rescue ValueRecord::Schema::TableNotFoundError => error
      error
    end
    expect(started.pop).to eq(:started)

    thread_two_ready = Queue.new
    thread_two = Thread.new do
      thread_two_ready << :ready
      begin
        cache.fetch("late_table")
      rescue ValueRecord::Schema::TableNotFoundError => error
        error
      end
    end
    thread_two_ready.pop
    wait_until_sleeping(thread_two)

    release << :fail

    error_one = thread_one.value
    error_two = thread_two.value

    expect(calls).to eq(1)
    expect(error_one).to be_a(ValueRecord::Schema::TableNotFoundError)
    expect(error_two).to be_a(ValueRecord::Schema::TableNotFoundError)
    expect(cache.cached?("late_table")).to be(false)
    expect(cache.size).to eq(0)

    expect(cache.fetch("late_table")).to equal(recovered_metadata)
    expect(calls).to eq(2)
    expect(cache.cached?("late_table")).to be(true)
    expect(cache.size).to eq(1)
  end

  it "reflects PostgreSQL DDL changes after invalidate, reload, and clear!" do
    with_test_adapter do |adapter, connection|
      connection.exec("CREATE TABLE profiles (id bigint PRIMARY KEY, handle text NOT NULL)")
      cache = described_class.for_adapter(adapter)

      initial = cache.fetch("profiles")
      expect(initial.column_names).to eq([:id, :handle])

      connection.exec("ALTER TABLE profiles ADD COLUMN nickname text")
      expect(cache.fetch("profiles")).to equal(initial)

      cache.invalidate("profiles")
      expect(cache.cached?("profiles")).to be(false)
      after_invalidate = cache.fetch("profiles")
      expect(after_invalidate.column_names).to eq([:id, :handle, :nickname])

      connection.exec("ALTER TABLE profiles ADD COLUMN website text")
      expect(cache.fetch("profiles")).to equal(after_invalidate)

      reloaded = cache.reload("profiles")
      expect(reloaded.column_names).to eq([:id, :handle, :nickname, :website])
      expect(cache.fetch("profiles")).to equal(reloaded)

      connection.exec("ALTER TABLE profiles ADD COLUMN locale text")
      cache.clear!
      expect(cache.size).to eq(0)
      after_clear = cache.fetch("profiles")
      expect(after_clear.column_names).to eq([:id, :handle, :nickname, :website, :locale])
    end
  end

  it "invalidates matching primary_key variants and nil-schema entries without evicting other tables or schemas" do
    with_test_adapter do |adapter, connection|
      connection.exec(<<~SQL)
        CREATE SCHEMA alt_schema;
        CREATE TABLE alt_schema.users (id bigint PRIMARY KEY);
      SQL

      cache = described_class.for_adapter(adapter)
      cache.fetch("users")
      cache.fetch("users", primary_key: :email)
      cache.fetch("users", primary_key: false)
      cache.fetch("alt_schema.users")
      cache.fetch("posts")
      expect(cache.size).to eq(5)

      cache.invalidate("users", primary_key: "email")
      expect(cache.cached?("users", primary_key: :email)).to be(false)
      expect(cache.cached?("users")).to be(true)
      expect(cache.cached?("users", primary_key: false)).to be(true)
      expect(cache.size).to eq(4)

      # Explicit public schema invalidates nil-schema entries whose TableMetadata#schema is "public".
      cache.invalidate("users", schema: "public")
      expect(cache.cached?("users")).to be(false)
      expect(cache.cached?("users", primary_key: false)).to be(false)
      expect(cache.cached?("alt_schema.users")).to be(true)
      expect(cache.cached?("posts")).to be(true)
      expect(cache.size).to eq(2)
    end
  end

  it "does not cache stale metadata when invalidate or clear! runs during an in-flight fetch" do
    stale_metadata = ValueRecord::Schema::TableMetadata.new(
      schema: "public", name: "users", relation_kind: :table, columns: [], primary_key: nil
    )
    fresh_metadata = ValueRecord::Schema::TableMetadata.new(
      schema: "public", name: "users", relation_kind: :table, columns: [], primary_key: :id
    )

    started = Queue.new
    release_stale = Queue.new
    calls_mutex = Mutex.new
    calls = 0

    introspector = Class.new do
      define_method(:inspect_table) do |_table_name, **|
        call_number = calls_mutex.synchronize { calls += 1 }
        if call_number == 1
          started << :started
          release_stale.pop
          stale_metadata
        else
          fresh_metadata
        end
      end
    end.new

    cache = described_class.new(introspector)

    stale_thread = Thread.new { cache.fetch("users") }
    expect(started.pop).to eq(:started)

    cache.invalidate("users")

    # A post-invalidation fetch must not join the stale flight and must store fresh metadata.
    expect(cache.fetch("users")).to equal(fresh_metadata)

    release_stale << :finish
    expect(stale_thread.value).to equal(stale_metadata)
    expect(cache.fetch("users")).to equal(fresh_metadata)
    expect(calls).to eq(2)

    # Also verify clear! prevents a stale in-flight load from repopulating an empty cache.
    clear_started = Queue.new
    clear_release = Queue.new
    clear_calls_mutex = Mutex.new
    clear_calls = 0

    clear_introspector = Class.new do
      define_method(:inspect_table) do |_table_name, **|
        call_number = clear_calls_mutex.synchronize { clear_calls += 1 }
        if call_number == 1
          clear_started << :started
          clear_release.pop
          stale_metadata
        else
          fresh_metadata
        end
      end
    end.new

    clear_cache = described_class.new(clear_introspector)
    in_flight_thread = Thread.new { clear_cache.fetch("users") }
    expect(clear_started.pop).to eq(:started)

    clear_cache.clear!
    clear_release << :finish
    expect(in_flight_thread.value).to equal(stale_metadata)
    expect(clear_cache.cached?("users")).to be(false)
    expect(clear_cache.size).to eq(0)

    expect(clear_cache.fetch("users")).to equal(fresh_metadata)
    expect(clear_calls).to eq(2)
  end

  it "isolates caches across separate PostgreSQL databases with zero class or global state" do
    suffix = SecureRandom.hex(4)
    db_a = "value_record_test_cache_a_#{suffix}"
    db_b = "value_record_test_cache_b_#{suffix}"

    begin
      TestSupport::TestDatabase.ensure_database!(db_a)
      TestSupport::TestDatabase.ensure_database!(db_b)

      TestSupport::TestDatabase.with_connection(db_a) do |conn_a|
        TestSupport::TestDatabase.with_connection(db_b) do |conn_b|
          conn_a.exec("CREATE TABLE items (alpha text PRIMARY KEY)")
          conn_b.exec("CREATE TABLE items (beta integer PRIMARY KEY)")

          cache_a = described_class.for_adapter(ValueRecord::Adapter.from_connection(conn_a))
          cache_b = described_class.for_adapter(ValueRecord::Adapter.from_connection(conn_b))

          meta_a = cache_a.fetch("items")
          meta_b = cache_b.fetch("items")

          expect(meta_a).to have_attributes(column_names: [:alpha], primary_key: :alpha)
          expect(meta_b).to have_attributes(column_names: [:beta], primary_key: :beta)
          expect(meta_a).not_to eq(meta_b)

          cache_a.clear!
          expect(cache_a.cached?("items")).to be(false)
          expect(cache_b.cached?("items")).to be(true)
          expect(cache_b.fetch("items")).to equal(meta_b)

          expect(described_class.class_variables).to be_empty
          expect(described_class.instance_variables).to be_empty
        end
      end
    ensure
      begin
        TestSupport::TestDatabase.drop!(db_a)
      ensure
        TestSupport::TestDatabase.drop!(db_b)
      end
    end
  end
end
