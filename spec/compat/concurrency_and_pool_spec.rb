# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "PostgreSQL concurrency, isolation, connection pool, and optimistic locking compatibility" do
  def build_barrier(timeout: 5)
    left = Queue.new
    right = Queue.new
    barrier_class = Class.new do
      define_method(:wait_left) do
        left << true
        raise "Barrier timed out waiting for right thread" if right.pop(timeout:).nil?
      end

      define_method(:wait_right) do
        right << true
        raise "Barrier timed out waiting for left thread" if left.pop(timeout:).nil?
      end
    end
    barrier_class.new
  end

  before(:context) do
    TestSupport::TestDatabase.setup!
  end

  before do
    TestSupport::TestDatabase.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }
  end

  def test_dbname
    ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")
  end

  def build_adapter(pool_size: 2, checkout_timeout: 5.0)
    config = ValueRecord::Config.new(dbname: test_dbname, pool_size:, checkout_timeout:)
    ValueRecord::Adapter.from_config(config, connector: ->(_) { TestSupport::TestDatabase.connect })
  end

  def build_model(table, adapter)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence
    end
    klass.table_name = table
    klass.adapter = adapter
    klass
  end

  def spawn_quiet_thread(&block)
    thread = Thread.new(&block)
    thread.report_on_exception = false
    thread
  end

  def terminate_backend!(admin, pid)
    admin.exec_params("SELECT pg_terminate_backend($1)", [pid])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
    loop do
      result = admin.exec_params("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [pid])
      alive = result.ntuples.positive?
      result.clear
      break unless alive
      raise "Backend #{pid} did not terminate within 5s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      Thread.pass
    end
  end

  describe "PostgreSQL deadlock detection (SQLSTATE 40P01) and savepoint recovery" do
    it "translates a two-session deadlock into DeadlockDetected with a sanitized message and keeps both connections reusable" do
      adapter = build_adapter(pool_size: 2)
      barrier = build_barrier
      secret_a = "deadlock-secret-alpha-99"
      secret_b = "deadlock-secret-beta-88"

      begin
        worker_a = spawn_quiet_thread do
          adapter.transaction do
            adapter.execute("SELECT id FROM companies WHERE id = $1 FOR UPDATE", [1])
            barrier.wait_left
            adapter.execute("UPDATE companies SET name = $1 WHERE id = $2", [secret_a, 2])
          end
          :committed
        rescue => error
          error
        end

        worker_b = spawn_quiet_thread do
          adapter.transaction do
            adapter.execute("SELECT id FROM companies WHERE id = $1 FOR UPDATE", [2])
            barrier.wait_right
            adapter.execute("UPDATE companies SET name = $1 WHERE id = $2", [secret_b, 1])
          end
          :committed
        rescue => error
          error
        end

        outcomes = [worker_a.value, worker_b.value]
        winners = outcomes.select { |outcome| outcome == :committed }
        errors = outcomes.grep(Exception)

        expect(winners.size).to eq(1)
        expect(errors.size).to eq(1)

        deadlock = errors.first
        expect(deadlock).to be_instance_of(ValueRecord::DeadlockDetected)
        expect(deadlock.sqlstate).to eq("40P01")
        expect(deadlock.constraint_name).to be_nil
        expect(deadlock.message).to eq("PostgreSQL deadlock detected (SQLSTATE 40P01)")
        expect(deadlock.message).not_to include(secret_a)
        expect(deadlock.message).not_to include(secret_b)

        expect(adapter).not_to be_in_transaction
        expect(adapter.open_transactions).to eq(0)

        # Both pooled connections must be returned idle and immediately reusable.
        check_barrier = build_barrier
        reused = [
          spawn_quiet_thread do
            adapter.with_connection do |conn|
              check_barrier.wait_left
              [conn.transaction_status, adapter.execute("SELECT 1").rows]
            end
          end,
          spawn_quiet_thread do
            adapter.with_connection do |conn|
              check_barrier.wait_right
              [conn.transaction_status, adapter.execute("SELECT 2").rows]
            end
          end
        ].map(&:value)

        expect(reused).to eq([[PG::PQTRANS_IDLE, [[1]]], [PG::PQTRANS_IDLE, [[2]]]])
      ensure
        adapter.close
      end
    end

    it "raises DeadlockDetected cleanly out of a nested savepoint without hanging or poisoning the pool" do
      adapter = build_adapter(pool_size: 2)
      barrier = build_barrier

      begin
        run_nested = lambda do |first_id, second_id, side|
          adapter.transaction do
            # Dirty the parent transaction without touching companies.
            adapter.execute("SELECT id FROM users LIMIT 1")
            adapter.transaction(requires_new: true) do
              adapter.execute("SELECT id FROM companies WHERE id = $1 FOR UPDATE", [first_id])
              (side == :left) ? barrier.wait_left : barrier.wait_right
              adapter.execute("UPDATE companies SET name = $1 WHERE id = $2", ["nested-#{side}", second_id])
            end
          end
          :committed
        rescue => error
          error
        end

        worker_a = spawn_quiet_thread { run_nested.call(1, 2, :left) }
        worker_b = spawn_quiet_thread { run_nested.call(2, 1, :right) }

        outcomes = [worker_a.value, worker_b.value]
        expect(outcomes.count(:committed)).to eq(1)
        errors = outcomes.grep(Exception)
        expect(errors.size).to eq(1)
        expect(errors.first).to be_instance_of(ValueRecord::DeadlockDetected)
        expect(errors.first.sqlstate).to eq("40P01")

        expect(adapter.execute("SELECT count(*) FROM companies").rows).to eq([[3]])
      ensure
        adapter.close
      end
    end

    it "recovers from a deadlock inside a nested savepoint so both outer transactions can continue and commit" do
      adapter = build_adapter(pool_size: 2)
      barrier = build_barrier
      deadlocks = 0
      mutex = Mutex.new

      begin
        run_recoverable = lambda do |first_id, second_id, side|
          adapter.transaction do
            adapter.execute("SELECT id FROM users LIMIT 1")
            begin
              adapter.transaction(requires_new: true) do
                adapter.execute("SELECT id FROM companies WHERE id = $1 FOR UPDATE", [first_id])
                (side == :left) ? barrier.wait_left : barrier.wait_right
                adapter.execute("UPDATE companies SET name = $1 WHERE id = $2", ["inner-#{side}", second_id])
              end
            rescue ValueRecord::DeadlockDetected
              mutex.synchronize { deadlocks += 1 }
            end
            adapter.execute("UPDATE companies SET name = $1 WHERE id = $2", ["recovered-#{second_id}", second_id])
          end
        end

        worker_a = spawn_quiet_thread { run_recoverable.call(1, 2, :left) }
        worker_b = spawn_quiet_thread { run_recoverable.call(2, 1, :right) }

        worker_a.value
        worker_b.value

        expect(deadlocks).to eq(1)
        names = adapter.execute("SELECT id, name FROM companies WHERE id IN (1, 2) ORDER BY id").rows
        expect(names).to eq([[1, "recovered-1"], [2, "recovered-2"]])
      ensure
        adapter.close
      end
    end
  end

  describe "PostgreSQL serialization failures (SQLSTATE 40001) and transaction isolation" do
    it "translates a SERIALIZABLE write-skew conflict into SerializationFailure and returns both connections to idle" do
      adapter = build_adapter(pool_size: 2)
      before_write = build_barrier
      after_write = build_barrier
      secret_a = "skew-secret-alpha"
      secret_b = "skew-secret-beta"

      begin
        run_skew = lambda do |slug, name, side|
          adapter.transaction(isolation: :serializable) do
            (side == :left) ? before_write.wait_left : before_write.wait_right
            active_count = adapter.execute("SELECT count(*) FROM companies WHERE active = true").rows.first.first
            adapter.execute(
              "INSERT INTO companies (name, slug, active) VALUES ($1, $2, true)",
              ["#{name}-#{active_count}", slug]
            )
            (side == :left) ? after_write.wait_left : after_write.wait_right
          end
          :committed
        rescue => error
          error
        end

        worker_a = spawn_quiet_thread { run_skew.call("skew-a", secret_a, :left) }
        worker_b = spawn_quiet_thread { run_skew.call("skew-b", secret_b, :right) }

        outcomes = [worker_a.value, worker_b.value]
        expect(outcomes.count(:committed)).to eq(1)
        errors = outcomes.grep(Exception)
        expect(errors.size).to eq(1)

        failure = errors.first
        expect(failure).to be_instance_of(ValueRecord::SerializationFailure)
        expect(failure.sqlstate).to eq("40001")
        expect(failure.constraint_name).to be_nil
        expect(failure.message).to eq("PostgreSQL serialization failure (SQLSTATE 40001)")
        expect(failure.message).not_to include(secret_a)
        expect(failure.message).not_to include(secret_b)

        # Only one insert committed; both connections are idle and usable.
        expect(adapter.execute("SELECT count(*) FROM companies WHERE active = true").rows).to eq([[3]])
        check_barrier = build_barrier
        statuses = [
          spawn_quiet_thread do
            adapter.with_connection do |conn|
              check_barrier.wait_left
              conn.transaction_status
            end
          end,
          spawn_quiet_thread do
            adapter.with_connection do |conn|
              check_barrier.wait_right
              conn.transaction_status
            end
          end
        ].map(&:value)
        expect(statuses).to eq([PG::PQTRANS_IDLE, PG::PQTRANS_IDLE])
      ensure
        adapter.close
      end
    end

    it "raises SerializationFailure cleanly inside a nested savepoint under SERIALIZABLE isolation" do
      adapter = build_adapter(pool_size: 2)
      before_write = build_barrier
      after_write = build_barrier

      begin
        run_nested_skew = lambda do |slug, side|
          adapter.transaction(isolation: :serializable) do
            adapter.execute("SELECT id FROM users LIMIT 1")
            adapter.transaction(requires_new: true) do
              (side == :left) ? before_write.wait_left : before_write.wait_right
              active_count = adapter.execute("SELECT count(*) FROM companies WHERE active = true").rows.first.first
              adapter.execute(
                "INSERT INTO companies (name, slug, active) VALUES ($1, $2, true)",
                ["nested-#{active_count}", slug]
              )
              (side == :left) ? after_write.wait_left : after_write.wait_right
            end
          end
          :committed
        rescue => error
          error
        end

        worker_a = spawn_quiet_thread { run_nested_skew.call("nested-skew-a", :left) }
        worker_b = spawn_quiet_thread { run_nested_skew.call("nested-skew-b", :right) }

        outcomes = [worker_a.value, worker_b.value]
        expect(outcomes.count(:committed)).to eq(1)
        errors = outcomes.grep(Exception)
        expect(errors.size).to eq(1)
        expect(errors.first).to be_instance_of(ValueRecord::SerializationFailure)
        expect(errors.first.sqlstate).to eq("40001")
      ensure
        adapter.close
      end
    end

    it "recovers from a SerializationFailure inside a nested savepoint so the outer transaction can commit" do
      adapter = build_adapter(pool_size: 2)
      right_started = Queue.new
      allow_right_commit = Queue.new
      right_finished = Queue.new

      begin
        writer = spawn_quiet_thread do
          adapter.transaction(isolation: :serializable) do
            adapter.execute("UPDATE companies SET name = 'Committed By Writer' WHERE id = 1")
            right_started << true
            raise "Timed out waiting for left transaction" if allow_right_commit.pop(timeout: 5).nil?
          end
          right_finished << true
        end

        raise "Timed out waiting for writer" if right_started.pop(timeout: 5).nil?

        adapter.transaction(isolation: :serializable) do
          adapter.execute("SELECT id FROM users WHERE id = 42")
          expect {
            adapter.transaction(requires_new: true) do
              adapter.execute("INSERT INTO companies (name, slug) VALUES ('Rolled Back', 'rolled-back-sp')")
              allow_right_commit << true
              raise "Timed out waiting for writer commit" if right_finished.pop(timeout: 5).nil?

              adapter.execute("UPDATE companies SET name = 'Conflicting Update' WHERE id = 1")
            end
          }.to raise_error(ValueRecord::SerializationFailure) { |error|
            expect(error.sqlstate).to eq("40001")
          }
          adapter.execute("UPDATE users SET bio = 'Outer Survived' WHERE id = 42")
        end

        writer.value

        expect(adapter.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Committed By Writer"]])
        expect(adapter.execute("SELECT slug FROM companies WHERE slug = 'rolled-back-sp'").rows).to be_empty
        expect(adapter.execute("SELECT bio FROM users WHERE id = 42").rows).to eq([["Outer Survived"]])
      ensure
        adapter.close
      end
    end

    it "translates a REPEATABLE READ concurrent update conflict into SerializationFailure and reuses both connections" do
      adapter = build_adapter(pool_size: 2)
      snapshot_taken = Queue.new
      writer_committed = Queue.new
      secret = "repeatable-read-secret-value"

      begin
        reader = spawn_quiet_thread do
          adapter.transaction(isolation: :repeatable_read) do
            # Take REPEATABLE READ snapshot before the concurrent writer updates row 1.
            initial_name = adapter.execute("SELECT name FROM companies WHERE id = 1").rows.first.first
            expect(initial_name).to eq("North Press")
            snapshot_taken << true
            raise "Timed out waiting for writer" if writer_committed.pop(timeout: 5).nil?

            adapter.execute("UPDATE companies SET name = $1 WHERE id = 1", [secret])
          end
        rescue => error
          error
        end

        raise "Timed out waiting for snapshot" if snapshot_taken.pop(timeout: 5).nil?

        adapter.transaction(isolation: :repeatable_read) do
          adapter.execute("UPDATE companies SET name = 'Winner' WHERE id = 1")
        end
        writer_committed << true

        failure = reader.value
        expect(failure).to be_instance_of(ValueRecord::SerializationFailure)
        expect(failure.sqlstate).to eq("40001")
        expect(failure.message).to eq("PostgreSQL serialization failure (SQLSTATE 40001)")
        expect(failure.message).not_to include(secret)

        # Both connections are reusable after the conflict.
        expect(adapter.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Winner"]])
        adapter.transaction { adapter.execute("UPDATE companies SET name = 'Reused' WHERE id = 1") }
        expect(adapter.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Reused"]])
      ensure
        adapter.close
      end
    end

    it "enforces READ COMMITTED (no dirty reads) and REPEATABLE READ (snapshot consistency) across connections" do
      adapter_a = build_adapter(pool_size: 1)
      adapter_b = build_adapter(pool_size: 1)

      begin
        # READ COMMITTED: uncommitted writes on B are invisible to A until B commits.
        adapter_a.transaction(isolation: :read_committed) do
          expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["North Press"]])

          adapter_b.transaction do
            adapter_b.execute("UPDATE companies SET name = 'Uncommitted' WHERE id = 1")
            expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["North Press"]])
          end

          expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Uncommitted"]])
        end

        # REPEATABLE READ: committed writes on B stay invisible inside A's snapshot.
        adapter_a.transaction(isolation: :repeatable_read) do
          expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Uncommitted"]])

          adapter_b.transaction do
            adapter_b.execute("UPDATE companies SET name = 'After Snapshot' WHERE id = 1")
          end

          expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Uncommitted"]])
        end

        expect(adapter_a.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["After Snapshot"]])
      ensure
        adapter_a.close
        adapter_b.close
      end
    end

    it "rejects setting isolation on nested joined transactions and nested savepoints" do
      adapter = build_adapter(pool_size: 1)

      begin
        adapter.transaction do
          expect {
            adapter.transaction(requires_new: false, isolation: :serializable) {}
          }.to raise_error(ValueRecord::TransactionError, /Cannot change isolation/)

          expect {
            adapter.transaction(requires_new: true, isolation: :repeatable_read) {}
          }.to raise_error(ValueRecord::TransactionError, /Cannot change isolation/)

          expect(adapter.open_transactions).to eq(1)
          adapter.execute("UPDATE companies SET name = 'Still Valid' WHERE id = 1")
        end

        expect(adapter.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["Still Valid"]])
      ensure
        adapter.close
      end
    end
  end

  describe "Connection pool contention, fairness, and killed backend recovery" do
    it "handles 8 concurrent threads running 10 queries each through a 2-connection pool without errors" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 2, checkout_timeout: 5.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })
      max_checked_out = 0
      stat_mutex = Mutex.new

      begin
        threads = 8.times.map do |thread_index|
          spawn_quiet_thread do
            10.times.map do |iteration|
              input = (thread_index * 100) + iteration
              pool.with_connection do |conn|
                current = pool.stats[:checked_out]
                stat_mutex.synchronize { max_checked_out = current if current > max_checked_out }
                result = conn.exec_params("SELECT $1::integer * 2", [input])
                value = Integer(result.getvalue(0, 0), 10)
                result.clear
                value
              end
            end
          end
        end

        results = threads.map(&:value)
        expected = 8.times.map { |t| 10.times.map { |i| ((t * 100) + i) * 2 } }
        expect(results).to eq(expected)
        expect(max_checked_out).to be <= 2
        expect(pool.stats[:checked_out]).to eq(0)
        expect(pool.stats[:idle]).to be <= 2
        expect(pool.stats[:size]).to be <= 2
      ensure
        pool.close
      end
    end

    it "wakes a waiting thread cleanly when the holding thread releases within checkout_timeout" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })
      holder_acquired = Queue.new
      release_holder = Queue.new

      begin
        holder = spawn_quiet_thread do
          pool.with_connection do |conn|
            holder_acquired << conn.backend_pid
            raise "Timed out waiting for release signal" if release_holder.pop(timeout: 5).nil?

            sleep 0.05
            :holder_done
          end
        end

        holder_pid = holder_acquired.pop(timeout: 5)
        expect(holder_pid).to be_a(Integer)

        waiter = spawn_quiet_thread do
          pool.with_connection do |conn|
            result = conn.exec_params("SELECT 42", [])
            value = Integer(result.getvalue(0, 0), 10)
            result.clear
            [conn.backend_pid, value]
          end
        end

        Thread.pass until waiter.status == "sleep" || !waiter.alive?
        release_holder << true

        expect(holder.value).to eq(:holder_done)
        waiter_pid, waiter_value = waiter.value
        expect(waiter_pid).to eq(holder_pid)
        expect(waiter_value).to eq(42)
        expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
      ensure
        pool.close
      end
    end

    it "raises ConnectionTimeoutError when the pool stays full past checkout_timeout and recovers after release" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 0.05)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })
      holder_acquired = Queue.new
      release_holder = Queue.new

      begin
        holder = spawn_quiet_thread do
          pool.with_connection do
            holder_acquired << true
            release_holder.pop(timeout: 5)
          end
        end

        expect(holder_acquired.pop(timeout: 5)).to be(true)

        timed_out_thread = spawn_quiet_thread do
          pool.with_connection { :unreachable }
        rescue => error
          error
        end

        expect(timed_out_thread.value).to be_instance_of(ValueRecord::ConnectionTimeoutError)

        release_holder << true
        holder.value

        recovered = spawn_quiet_thread do
          pool.with_connection do |conn|
            result = conn.exec_params("SELECT 7", [])
            value = Integer(result.getvalue(0, 0), 10)
            result.clear
            value
          end
        end

        expect(recovered.value).to eq(7)
        expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
      ensure
        pool.close
      end
    end

    it "discards a connection killed by pg_terminate_backend during checkout and opens a fresh live connection next" do
      adapter = build_adapter(pool_size: 1)
      admin = TestSupport::TestDatabase.connect

      begin
        killed_pid = nil
        expect {
          adapter.with_connection do |conn|
            killed_pid = conn.backend_pid
            terminate_backend!(admin, killed_pid)
            adapter.execute("SELECT 1")
          end
        }.to raise_error(ValueRecord::ConnectionError) do |error|
          expect(error.message).to include("PostgreSQL connection error")
        end

        fresh_pid = adapter.with_connection(&:backend_pid)
        expect(fresh_pid).not_to eq(killed_pid)
        expect(adapter.execute("SELECT 99").rows).to eq([[99]])
      ensure
        adapter.close
        admin.close unless admin.finished?
      end
    end

    it "discards a connection killed by pg_terminate_backend before release even without executing another query" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })
      admin = TestSupport::TestDatabase.connect

      begin
        killed_pid = pool.with_connection do |conn|
          pid = conn.backend_pid
          terminate_backend!(admin, pid)
          pid
        end

        expect(pool.stats).to eq(size: 0, checked_out: 0, idle: 0, pool_size: 1)

        fresh_pid, value = pool.with_connection do |conn|
          result = conn.exec_params("SELECT 123", [])
          val = Integer(result.getvalue(0, 0), 10)
          result.clear
          [conn.backend_pid, val]
        end

        expect(fresh_pid).not_to eq(killed_pid)
        expect(value).to eq(123)
      ensure
        pool.close
        admin.close unless admin.finished?
      end
    end

    it "replaces an idle pooled connection killed by pg_terminate_backend automatically on the next checkout" do
      adapter = build_adapter(pool_size: 1)
      admin = TestSupport::TestDatabase.connect

      begin
        killed_pid = adapter.with_connection(&:backend_pid)
        terminate_backend!(admin, killed_pid)

        expect(adapter.execute("SELECT 321").rows).to eq([[321]])
        fresh_pid = adapter.with_connection(&:backend_pid)
        expect(fresh_pid).not_to eq(killed_pid)
      ensure
        adapter.close
        admin.close unless admin.finished?
      end
    end

    it "keeps a healthy idle connection reusable even when asynchronous NOTIFY bytes are pending" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })
      admin = TestSupport::TestDatabase.connect

      begin
        original_pid = pool.with_connection do |conn|
          conn.exec("LISTEN pool_health_channel")&.clear
          conn.backend_pid
        end

        admin.exec("NOTIFY pool_health_channel, 'ping'")&.clear

        reused_pid, notice = pool.with_connection do |conn|
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
          loop do
            received = conn.notifies
            break [conn.backend_pid, received] if received
            break [conn.backend_pid, nil] if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            conn.consume_input
            Thread.pass
          end.tap { conn.exec("UNLISTEN pool_health_channel")&.clear }
        end

        expect(reused_pid).to eq(original_pid)
        expect(notice).to include(relname: "pool_health_channel", extra: "ping")
      ensure
        pool.close
        admin.close unless admin.finished?
      end
    end

    it "cleans up transaction stack and recovers when a backend is killed mid-transaction" do
      adapter = build_adapter(pool_size: 1)
      admin = TestSupport::TestDatabase.connect

      begin
        killed_pid = nil
        expect {
          adapter.transaction do
            killed_pid = adapter.with_connection(&:backend_pid)
            adapter.execute("UPDATE companies SET name = 'Mid Tx' WHERE id = 1")
            terminate_backend!(admin, killed_pid)
            adapter.execute("SELECT 1")
          end
        }.to raise_error(ValueRecord::ConnectionError)

        expect(adapter).not_to be_in_transaction
        expect(adapter.open_transactions).to eq(0)

        fresh_pid = adapter.with_connection(&:backend_pid)
        expect(fresh_pid).not_to eq(killed_pid)
        expect(adapter.execute("SELECT name FROM companies WHERE id = 1").rows).to eq([["North Press"]])
      ensure
        adapter.close
        admin.close unless admin.finished?
      end
    end

    it "never hands an aborted or open-transaction connection from with_connection to another thread" do
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { TestSupport::TestDatabase.connect })

      begin
        # Case 1: Aborted transaction (PQTRANS_INERROR) inside with_connection.
        aborted_pid = nil
        expect {
          pool.with_connection do |conn|
            aborted_pid = conn.backend_pid
            conn.exec("BEGIN")
            conn.exec("INSERT INTO companies (name, slug) VALUES ('Dirty', 'dirty-aborted')")
            conn.exec("SELECT 1 / 0")
          end
        }.to raise_error(PG::DivisionByZero)

        expect(pool.stats).to eq(size: 0, checked_out: 0, idle: 0, pool_size: 1)

        next_pid, next_status = spawn_quiet_thread do
          pool.with_connection { |conn| [conn.backend_pid, conn.transaction_status] }
        end.value

        expect(next_pid).not_to eq(aborted_pid)
        expect(next_status).to eq(PG::PQTRANS_IDLE)

        # Case 2: Open uncommitted transaction (PQTRANS_INTRANS) abandoned on Ruby exception.
        dirty_pid = nil
        expect {
          pool.with_connection do |conn|
            dirty_pid = conn.backend_pid
            conn.exec("BEGIN")
            conn.exec("INSERT INTO companies (name, slug) VALUES ('Dirty', 'dirty-open')")
            raise "boom inside raw transaction"
          end
        }.to raise_error(RuntimeError, "boom inside raw transaction")

        expect(pool.stats).to eq(size: 0, checked_out: 0, idle: 0, pool_size: 1)

        clean_pid, clean_status, dirty_count = spawn_quiet_thread do
          pool.with_connection do |conn|
            result = conn.exec("SELECT count(*) FROM companies WHERE slug LIKE 'dirty-%'")
            count = Integer(result.getvalue(0, 0), 10)
            result.clear
            [conn.backend_pid, conn.transaction_status, count]
          end
        end.value

        expect(clean_pid).not_to eq(dirty_pid)
        expect(clean_status).to eq(PG::PQTRANS_IDLE)
        expect(dirty_count).to eq(0)
      ensure
        pool.close
      end
    end
  end

  describe "Concurrent two-connection optimistic locking races" do
    it "allows exactly one concurrent update! to win and raises StaleRecordError for the loser" do
      adapter_a = build_adapter(pool_size: 1)
      adapter_b = build_adapter(pool_size: 1)
      barrier = build_barrier

      begin
        user_model_a = build_model(:users, adapter_a)
        user_model_b = build_model(:users, adapter_b)
        user_model_a.optimistic_locking true
        user_model_b.optimistic_locking true

        # Warm schema cache on both models before the barrier so both threads race on UPDATE.
        user_model_a.schema_cache.fetch(:users)
        user_model_b.schema_cache.fetch(:users)

        worker_a = spawn_quiet_thread do
          user = user_model_a.find(42)
          expect(user.lock_version).to eq(0)
          barrier.wait_left
          user_model_a.update!(user.with(bio: "Updated by A"))
        rescue => error
          error
        end

        worker_b = spawn_quiet_thread do
          user = user_model_b.find(42)
          expect(user.lock_version).to eq(0)
          barrier.wait_right
          user_model_b.update!(user.with(bio: "Updated by B"))
        rescue => error
          error
        end

        outcomes = [worker_a.value, worker_b.value]
        winners = outcomes.grep(ValueRecord::Record)
        errors = outcomes.grep(Exception)

        expect(winners.size).to eq(1)
        expect(errors.size).to eq(1)

        winner = winners.first
        stale_error = errors.first
        expect(winner.lock_version).to eq(1)
        expect(["Updated by A", "Updated by B"]).to include(winner.bio)

        expect(stale_error).to be_instance_of(ValueRecord::StaleRecordError)
        expect(stale_error.primary_key).to eq(:id)
        expect(stale_error.locking_column).to eq(:lock_version)

        persisted = user_model_a.find(42)
        expect(persisted.lock_version).to eq(1)
        expect(persisted.bio).to eq(winner.bio)
      ensure
        adapter_a.close
        adapter_b.close
      end
    end

    it "allows exactly one concurrent update! to win when two threads share one pooled model" do
      adapter = build_adapter(pool_size: 2)
      barrier = build_barrier

      begin
        user_model = build_model(:users, adapter)
        user_model.optimistic_locking true
        user_model.schema_cache.fetch(:users)

        worker_a = spawn_quiet_thread do
          user = user_model.find(42)
          barrier.wait_left
          user_model.update!(user.with(bio: "Shared A"))
        rescue => error
          error
        end

        worker_b = spawn_quiet_thread do
          user = user_model.find(42)
          barrier.wait_right
          user_model.update!(user.with(bio: "Shared B"))
        rescue => error
          error
        end

        outcomes = [worker_a.value, worker_b.value]
        winners = outcomes.grep(ValueRecord::Record)
        errors = outcomes.grep(Exception)

        expect(winners.size).to eq(1)
        expect(errors.size).to eq(1)
        expect(winners.first.lock_version).to eq(1)
        expect(errors.first).to be_instance_of(ValueRecord::StaleRecordError)
        expect(user_model.find(42).lock_version).to eq(1)
      ensure
        adapter.close
      end
    end

    it "lets the loser retry cleanly from a fresh snapshot without losing the winner's edit" do
      adapter_a = build_adapter(pool_size: 1)
      adapter_b = build_adapter(pool_size: 1)
      barrier = build_barrier

      begin
        user_model_a = build_model(:users, adapter_a)
        user_model_b = build_model(:users, adapter_b)
        user_model_a.optimistic_locking true
        user_model_b.optimistic_locking true

        run_with_retry = lambda do |model, field, value, side|
          retries = 0
          user = model.find(42)
          (side == :left) ? barrier.wait_left : barrier.wait_right
          begin
            model.update!(user.with(field => value))
          rescue ValueRecord::StaleRecordError
            retries += 1
            user = model.find(42)
            retry
          end
          retries
        end

        worker_a = spawn_quiet_thread { run_with_retry.call(user_model_a, :first_name, "Samuel", :left) }
        worker_b = spawn_quiet_thread { run_with_retry.call(user_model_b, :bio, "Chief Editor", :right) }

        retries = [worker_a.value, worker_b.value]
        expect(retries.sort).to eq([0, 1])

        final_user = user_model_a.find(42)
        expect(final_user).to have_attributes(
          first_name: "Samuel",
          bio: "Chief Editor",
          lock_version: 2
        )
      ensure
        adapter_a.close
        adapter_b.close
      end
    end

    it "resolves a concurrent update! vs delete! race on the same versioned record cleanly" do
      adapter_a = build_adapter(pool_size: 1)
      adapter_b = build_adapter(pool_size: 1)
      barrier = build_barrier

      begin
        post_model_a = build_model(:posts, adapter_a)
        post_model_b = build_model(:posts, adapter_b)
        post_model_a.optimistic_locking true
        post_model_b.optimistic_locking true

        post_model_a.schema_cache.fetch(:posts)
        post_model_b.schema_cache.fetch(:posts)

        updater = spawn_quiet_thread do
          post = post_model_a.find(2)
          barrier.wait_left
          [:updated, post_model_a.update!(post.with(title: "Race Winner"))]
        rescue => error
          [:update_error, error]
        end

        deleter = spawn_quiet_thread do
          post = post_model_b.find(2)
          barrier.wait_right
          [:deleted, post_model_b.delete!(post)]
        rescue => error
          [:delete_error, error]
        end

        update_tag, update_result = updater.value
        delete_tag, delete_result = deleter.value

        if update_tag == :updated
          expect(update_result.lock_version).to eq(1)
          expect(delete_tag).to eq(:delete_error)
          expect(delete_result).to be_instance_of(ValueRecord::StaleRecordError)
          expect(post_model_a.find(2).title).to eq("Race Winner")
        else
          expect(delete_tag).to eq(:deleted)
          expect(delete_result).to be_new_record
          expect(update_tag).to eq(:update_error)
          expect(update_result).to be_instance_of(ValueRecord::RecordNotFound)
          expect(post_model_a.find_by(id: 2)).to be_nil
        end
      ensure
        adapter_a.close
        adapter_b.close
      end
    end
  end
end
