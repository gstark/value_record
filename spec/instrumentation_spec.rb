# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/schema"

RSpec.describe ValueRecord::Adapter, "SQL instrumentation" do
  let(:database) { TestSupport::TestDatabase }
  let(:password) { "secret-database-password" }
  let(:config) { {dbname: "value_record_test", password:} }
  let(:adapter) { described_class.from_config(config, connector: ->(_) { database.connect }) }

  before(:context) { TestSupport::TestDatabase.setup! }

  after do
    adapter.close
    database.reset!
  end

  it "skips timing and event construction without subscribers" do
    adapter.with_connection do
      expect(Process).not_to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC)
      expect(ValueRecord::QueryEvent).not_to receive(:new)
      expect(adapter.execute("SELECT 1").rows).to eq([[1]])
    end
  end

  it "emits immutable statement metadata for successful application queries until unsubscribed" do
    events = []
    token = adapter.subscribe { |event| events << event }
    sql = +"INSERT INTO users (first_name, last_name) VALUES ($1, $2), ($2, $1)"
    adapter.execute(sql, ["Sam", "Lee"])
    adapter.execute("  select * FROM users")
    adapter.execute("UPDATE users SET active = false WHERE first_name = $1", ["Sam"])
    adapter.execute("DELETE FROM users WHERE active")
    adapter.unsubscribe(token)
    adapter.execute("SELECT 1")

    expect(events.map(&:category)).to eq(%i[insert select update delete])
    expect(events.map(&:affected_rows)).to eq([2, 2, 1, 1])
    expect(events.map(&:bind_count)).to eq([2, 0, 1, 0])
    expect(events.first.sql).to eq(sql)
    expect(sql).not_to be_frozen
    events.each do |event|
      expect(event).to be_a(ValueRecord::QueryEvent).and be_frozen
      expect(event.sql).to be_frozen
      expect(event.duration_ms).to be_a(Float).and be >= 0
      expect(event).to be_application
      expect(event).not_to be_schema
      expect(event).to be_succeeded
      expect(event).not_to be_failed
      expect([event.error_class, event.sqlstate, event.constraint_name]).to eq([nil, nil, nil])
    end
  end

  it "reports only sanitized diagnostics for failed statements" do
    secret = "super-secret-email-42@example.com"
    sql = "INSERT INTO users (first_name, last_name, email) VALUES ($1, $2, $3)"
    binds = ["Sam", "Lee", secret]
    adapter.execute(sql, binds)
    events = []
    adapter.subscribe(events.method(:<<))

    expect { adapter.execute(sql, binds) }.to raise_error(ValueRecord::UniqueViolation)
    expect { adapter.execute("SELECT missing_column, $1::text", [secret]) }
      .to raise_error(ValueRecord::InvalidStatementError)

    expect(events.map(&:error_class)).to eq(%w[ValueRecord::UniqueViolation ValueRecord::InvalidStatementError])
    expect(events.map(&:sqlstate)).to eq(%w[23505 42703])
    expect(events.map(&:constraint_name)).to eq(["users_email_key", nil])
    expect(events.map(&:bind_count)).to eq([3, 1])
    events.each do |event|
      expect(event).to be_failed
      expect(event).not_to be_succeeded
      expect(event.affected_rows).to be_nil
      expect(event.duration_ms).to be >= 0
      expect(event.to_h.values.grep(String)).to all(be_frozen)
      [event.sql, event.inspect, *event.to_h.values.map(&:inspect)].each do |text|
        [secret, password, "DETAIL:"].each { |sensitive| expect(text).not_to include(sensitive) }
      end
    end
  end

  it "accepts an initial subscriber on pooled and borrowed adapters without revealing driver errors" do
    events = []
    subscriber = events.method(:<<)
    pooled = described_class.from_config(config, connector: ->(_) { database.connect }, subscriber:)
    pooled.execute("SELECT 1")

    connection = instance_double(PG::Connection, finished?: false)
    allow(connection).to receive(:exec_params).and_raise(PG::ConnectionBad, "postgres://me:#{password}@db/test")
    borrowed = described_class.from_connection(connection, subscriber:)
    expect { borrowed.execute("SELECT 2") }.to raise_error(ValueRecord::ConnectionError)

    expect(events.map(&:error_class)).to eq([nil, "ValueRecord::ConnectionError"])
    expect(events.inspect).not_to include(password)
  ensure
    pooled&.close
    borrowed&.close
  end

  it "distinguishes catalog reads and transaction control from application queries" do
    events = []
    adapter.subscribe(events.method(:<<))
    adapter.transaction do
      ValueRecord::Schema::Introspector.new(adapter).inspect_table(:users)
      adapter.transaction(requires_new: true) do
        adapter.execute("SELECT 1")
        raise ValueRecord::Rollback
      end
    end
    adapter.transaction { raise ValueRecord::Rollback }

    expect(events.select(&:schema?).map(&:category)).to eq([:schema])
    expect(events.select(&:application?).map(&:sql)).to eq(["SELECT 1"])
    controls = events.select { |event| event.category == :transaction }
    expect(controls.map(&:sql)).to eq([
      "BEGIN", "SAVEPOINT value_record_sp_1", "ROLLBACK TO SAVEPOINT value_record_sp_1",
      "RELEASE SAVEPOINT value_record_sp_1", "COMMIT", "BEGIN", "ROLLBACK"
    ])
    expect(controls).to all(be_succeeded)
  end

  it "infers leading keywords and accepts explicit categories and schema flags" do
    events = []
    adapter.subscribe(events.method(:<<))
    adapter.execute("WITH sample AS (SELECT 1) SELECT * FROM sample")
    adapter.execute("SHOW TIME ZONE")
    adapter.execute("SELECT 1", schema: true)
    adapter.execute("SELECT 2", category: :schema)
    adapter.execute("SELECT 3", category: :other)
    adapter.with_connection do
      adapter.execute("begin")
      adapter.execute("SAVEPOINT check_category")
      adapter.execute("RELEASE SAVEPOINT check_category")
      adapter.execute("ROLLBACK")
      adapter.execute("BEGIN")
      adapter.execute("COMMIT")
    end

    expect(events.map(&:category)).to eq(%i[select other schema schema other] + [:transaction] * 6)
    expect(events.select(&:schema?).map(&:sql)).to eq(["SELECT 1", "SELECT 2"])
  end

  it "isolates subscriber failures and mutation attempts from commits, rollbacks and query results" do
    events = []
    adapter.subscribe { raise "subscriber exploded" }
    adapter.subscribe { |event| event.sql.clear }
    adapter.subscribe { |event| events << event }

    sql = "INSERT INTO companies (name, slug) VALUES ($1, $1)"
    result = adapter.transaction { adapter.execute(sql, ["kept"]) }
    expect(result.affected_rows).to eq(1)
    expect {
      adapter.transaction { adapter.execute(sql, ["kept"]) }
    }.to raise_error(ValueRecord::UniqueViolation)
    rolled_back = adapter.transaction do
      adapter.execute(sql, ["discarded"])
      raise ValueRecord::Rollback
    end
    expect(rolled_back).to be_nil
    expect(adapter.execute("SELECT slug FROM companies").rows).to eq([["kept"]])
    expect(events.select(&:failed?).map(&:error_class)).to eq(["ValueRecord::UniqueViolation"])
    expect(events.map(&:sql)).to eq([
      "BEGIN", sql, "COMMIT", "BEGIN", sql, "ROLLBACK", "BEGIN", sql, "ROLLBACK", "SELECT slug FROM companies"
    ])
  end

  it "removes scoped subscribers even when the block raises" do
    events = []
    subscriber = events.method(:<<)
    expect {
      adapter.with_subscriber(subscriber) do
        adapter.execute("SELECT 1")
        raise "stopped"
      end
    }.to raise_error(RuntimeError, "stopped")
    adapter.execute("SELECT 2")
    expect(events.map(&:sql)).to eq(["SELECT 1"])
  end

  it "returns the block result and frozen application events from a capture" do
    capture = adapter.capture_queries do
      adapter.transaction do
        ValueRecord::Schema::Introspector.new(adapter).inspect_table(:users)
        adapter.execute("SELECT 1")
        adapter.execute("SELECT 2")
      end
    end

    expect(capture).to be_a(ValueRecord::Instrumentation::Capture).and be_frozen
    expect(capture.result.rows).to eq([[2]])
    expect(capture.events).to be_frozen
    expect(capture.events.map(&:sql)).to eq(["SELECT 1", "SELECT 2"])
    expect(capture.application_events).to eq(capture.events)
    expect(capture.schema_events).to be_empty
    expect(capture.transaction_events).to be_empty
    expect(capture.count).to eq(2)
  end

  it "includes schema reads and transaction control independently on request" do
    work = lambda do
      adapter.transaction do
        ValueRecord::Schema::Introspector.new(adapter).inspect_table(:users)
        adapter.execute("SELECT 1")
      end
    end
    expect(adapter.count_queries(&work)).to eq(1)
    expect(adapter.count_queries(include_schema: true, &work)).to eq(2)
    expect(adapter.count_queries(include_transactions: true, &work)).to eq(3)

    capture = adapter.capture_queries(include_schema: true, include_transactions: true, &work)
    expect(capture.count).to eq(4)
    expect(capture.application_events.map(&:sql)).to eq(["SELECT 1"])
    expect(capture.schema_events.map(&:category)).to eq([:schema])
    expect(capture.transaction_events.map(&:sql)).to eq(%w[BEGIN COMMIT])
  end

  it "keeps overlapping captures local to each thread and persistent subscriptions adapter-wide" do
    observed = Queue.new
    token = adapter.subscribe { |event| observed << event.sql }
    outer = adapter.capture_queries do
      inner = Thread.new do
        adapter.capture_queries { adapter.execute("SELECT 1") }
      end.value
      adapter.execute("SELECT 2")
      inner
    end
    adapter.unsubscribe(token)

    expect(outer.result.events.map(&:sql)).to eq(["SELECT 1"])
    expect(outer.events.map(&:sql)).to eq(["SELECT 2"])
    expect(observed.size).to eq(2)
    expect([observed.pop, observed.pop]).to eq(["SELECT 1", "SELECT 2"])
  end

  it "applies concurrent subscription changes to the next event" do
    seen = []
    token = nil
    adapter.subscribe do |event|
      next unless event.sql == "SELECT 1"

      Thread.new do
        adapter.unsubscribe(token)
        adapter.subscribe { |next_event| seen << [:new, next_event.sql] }
      end.value
    end
    token = adapter.subscribe { |event| seen << [:original, event.sql] }
    adapter.execute("SELECT 1")
    adapter.execute("SELECT 2")

    expect(seen).to eq([[:original, "SELECT 1"], [:new, "SELECT 2"]])
  end

  it "keeps unrecognized category values out of events" do
    capture = adapter.capture_queries { adapter.execute("SELECT 1", category: +password) }
    expect(capture.events.first.category).to eq(:other)
    expect(capture.events.first.inspect).not_to include(password)
  end

  it "preserves the database failure for a statement with invalid UTF-8" do
    events = []
    adapter.subscribe(events.method(:<<))
    expect { adapter.execute("SELECT '\xFF'") }.to raise_error(ValueRecord::StatementError)
    expect(events.first.sqlstate).to eq("22021")
  end

  it "does not copy caller metadata attached to the SQL string" do
    sql = +"SELECT $1::text"
    sql.instance_variable_set(:@password, password)
    capture = adapter.capture_queries { adapter.execute(sql.freeze, [password]) }
    expect(capture.events.first.sql.instance_variables).to be_empty
  end
end
