# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Concurrency, Fiber, fork, interrupt, and cache hardening (P1 #20-#26)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "does not leak ConnectionPool slots on asynchronous Thread#raise during checkout (P1 #20)" do
    started = Queue.new
    gate = Queue.new
    calls = 0

    connector = lambda do |_config|
      calls += 1
      if calls == 1
        started << true
        gate.pop
      end
      Struct.new(:finished?).new(false)
    end

    config = ValueRecord::Config.new(dbname: "value_record_test", pool_size: 1, checkout_timeout: 0.5)
    pool = ValueRecord::ConnectionPool.new(config, connector:)

    worker = Thread.new do
      pool.with_connection { :never }
    rescue ValueRecord::ConnectionError, RuntimeError
      :interrupted
    end

    started.pop
    worker.raise(RuntimeError, "async interrupt")
    expect(worker.value).to eq(:interrupted)
    expect(pool.stats[:checked_out]).to eq(0)

    # Subsequent checkout succeeds immediately with pool_size: 1.
    expect(pool.with_connection { :ok }).to eq(:ok)
    pool.close
  end

  it "does not orphan Schema::Cache @in_flight entries on asynchronous Thread#raise (P1 #21)" do
    started = Queue.new
    gate = Queue.new
    attempts = 0

    introspector = Object.new
    introspector.define_singleton_method(:connection_held?) { false }
    introspector.define_singleton_method(:inspect_table) do |table, **|
      attempts += 1
      if attempts == 1
        started << true
        gate.pop
      end
      ValueRecord::Schema::TableMetadata.new(schema: "public", name: table, columns: [], relation_kind: :table, primary_key: nil)
    end

    cache = ValueRecord::Schema::Cache.new(introspector)
    worker = Thread.new do
      cache.fetch("users")
    rescue RuntimeError
      :interrupted
    end

    started.pop
    worker.raise(RuntimeError, "async interrupt")
    expect(worker.value).to eq(:interrupted)

    # Second caller must not hang waiting on the dead in-flight entry.
    second = Thread.new { cache.fetch("users") }
    expect(second.join(2)).not_to be_nil
    expect(second.value.name).to eq("users")
  end

  it "avoids prepared statement name collisions between two Adapter.from_connection wrappers (P1 #22)" do
    TestSupport::TestDatabase.connect do |connection|
      first = ValueRecord::Adapter.from_connection(connection, prepared_statements: true)
      second = ValueRecord::Adapter.from_connection(connection, prepared_statements: true)

      expect(first.execute("SELECT $1::int AS a", [10], preparable: true).rows).to eq([[10]])
      expect(second.execute("SELECT $1::text AS b", ["hello"], preparable: true).rows).to eq([["hello"]])
      expect(first.execute("SELECT $1::int AS a", [20], preparable: true).rows).to eq([[20]])
      expect(second.execute("SELECT $1::text AS b", ["world"], preparable: true).rows).to eq([["world"]])

      first.close
      second.close
    end
  end

  it "isolates ConnectionPool checkouts and transactions across Fibers on the same Thread (P1 #23)" do
    adapter = ValueRecord::Adapter.from_config(TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 2))
    TestSupport::TestDatabase.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }

    begin
      fiber_a_pid = nil
      fiber_b_pid = nil

      fiber_a = Fiber.new do
        adapter.transaction do
          fiber_a_pid = adapter.execute("SELECT pg_backend_pid()").rows.first.first
          adapter.execute(
            "INSERT INTO companies (name, slug) VALUES ($1, $2)",
            ["Fiber A Corp", "fiber-a-corp"]
          )
          Fiber.yield(:a_inserted)
          :a_committed
        end
      end

      fiber_b = Fiber.new do
        adapter.transaction do
          fiber_b_pid = adapter.execute("SELECT pg_backend_pid()").rows.first.first
          adapter.execute(
            "INSERT INTO companies (name, slug) VALUES ($1, $2)",
            ["Fiber B Corp", "fiber-b-corp"]
          )
          Fiber.yield(:b_inserted)
          raise ValueRecord::Rollback
        end
      end

      expect(fiber_a.resume).to eq(:a_inserted)
      expect(fiber_b.resume).to eq(:b_inserted)
      expect(fiber_a_pid).not_to eq(fiber_b_pid)

      expect(fiber_b.resume).to be_nil
      expect(fiber_a.resume).to eq(:a_committed)

      slugs = adapter.execute(
        "SELECT slug FROM companies WHERE slug IN ($1, $2) ORDER BY slug",
        ["fiber-a-corp", "fiber-b-corp"]
      ).rows.flatten
      expect(slugs).to eq(["fiber-a-corp"])
    ensure
      adapter.execute("DELETE FROM companies WHERE slug IN ('fiber-a-corp', 'fiber-b-corp')")
      adapter.close
    end
  end

  it "resets idle pooled connections safely after Process.fork without breaking the parent (P1 #24)" do
    skip "Process.fork is unavailable" unless Process.respond_to?(:fork)

    adapter = ValueRecord::Adapter.from_config(TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 2))
    begin
      parent_pid = adapter.execute("SELECT pg_backend_pid()").rows.first.first

      reader, writer = IO.pipe
      child_pid = Process.fork do
        reader.close
        child_backend_pid = adapter.execute("SELECT pg_backend_pid()").rows.first.first
        adapter.close
        writer.write(child_backend_pid.to_s)
        writer.close
        exit!(0)
      end

      writer.close
      child_backend_pid = reader.read.to_i
      reader.close
      _, status = Process.wait2(child_pid)

      expect(status).to be_success
      expect(child_backend_pid).to be_positive
      expect(child_backend_pid).not_to eq(parent_pid)

      # Parent's idle pooled connection must remain healthy and usable.
      expect(adapter.execute("SELECT pg_backend_pid()").rows.first.first).to eq(parent_pid)
    ensure
      adapter.close
    end
  end

  it "rolls back cleanly when adapter.close is called during an active transaction (P1 #25)" do
    TestSupport::TestDatabase.connect do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)

      expect do
        adapter.transaction do
          adapter.execute(
            "INSERT INTO companies (name, slug) VALUES ($1, $2)",
            ["Closed Mid Tx", "closed-mid-tx"]
          )
          adapter.close
          raise "abort after close"
        end
      end.to raise_error(RuntimeError, "abort after close")

      expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
      count = connection.exec_params("SELECT COUNT(*) FROM companies WHERE slug = $1", ["closed-mid-tx"]).getvalue(0, 0).to_i
      expect(count).to eq(0)
    end

    # Normal block exit after adapter.close also rolls back and raises ConnectionClosedError.
    TestSupport::TestDatabase.connect do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)

      expect do
        adapter.transaction do
          adapter.execute(
            "INSERT INTO companies (name, slug) VALUES ($1, $2)",
            ["Closed Normal Exit", "closed-normal-exit"]
          )
          adapter.close
        end
      end.to raise_error(ValueRecord::ConnectionClosedError)

      expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
      count = connection.exec_params("SELECT COUNT(*) FROM companies WHERE slug = $1", ["closed-normal-exit"]).getvalue(0, 0).to_i
      expect(count).to eq(0)
    end
  end

  it "never mixes SQL or mappers across concurrent PointTemplateCache lookups (P1 #26)" do
    adapter = ValueRecord::Adapter.from_config(TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 4))
    TestSupport::TestDatabase.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }

    user_model = Class.new(ValueRecord::Record) do
      table_name :users
    end
    company_model = Class.new(ValueRecord::Record) do
      table_name :companies
    end

    begin
      user_id = adapter.execute("SELECT id FROM users ORDER BY id LIMIT 1").rows.first.first
      company_id = adapter.execute("SELECT id FROM companies ORDER BY id LIMIT 1").rows.first.first
      executor = ValueRecord::Relation::Executor.new(model: user_model, adapter:)

      user_rel = ValueRecord::Relation.new(user_model, executor:)
      company_rel = ValueRecord::Relation.new(company_model, executor:)

      errors = Queue.new
      threads = 4.times.map do |idx|
        Thread.new do
          30.times do
            if idx.even?
              record = user_rel.find(user_id)
              raise "Expected User record, got #{record.class}" unless record.is_a?(user_model) && record.id == user_id
            else
              record = company_rel.find(company_id)
              raise "Expected Company record, got #{record.class}" unless record.is_a?(company_model) && record.id == company_id
            end
          end
        rescue => error
          errors << error
        end
      end

      threads.each(&:join)
      expect(errors).to be_empty
    ensure
      adapter.close
    end
  end
end
