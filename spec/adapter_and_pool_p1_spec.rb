# frozen_string_literal: true

require "date"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Adapter and ConnectionPool P1 hardening" do
  before(:context) { TestSupport::TestDatabase.setup! }

  def test_dbname
    ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")
  end

  def with_isolated_schema
    schema = "vr_p1_#{Process.pid}_#{rand(100_000..999_999)}"
    TestSupport::TestDatabase.connect do |connection|
      connection.exec("CREATE SCHEMA #{schema}")
      yield connection, schema
    ensure
      if connection && !connection.finished?
        connection.exec("ROLLBACK") if connection.transaction_status != PG::PQTRANS_IDLE
        connection.exec("SET client_min_messages TO warning; DROP SCHEMA IF EXISTS #{schema} CASCADE")
      end
    end
  end

  def spawn_quiet_thread(&block)
    thread = Thread.new(&block)
    thread.report_on_exception = false
    thread
  end

  def track_exec_prepared(connection)
    calls = 0
    original = connection.method(:exec_prepared)
    allow(connection).to receive(:exec_prepared) do |*args|
      calls += 1
      original.call(*args)
    end
    -> { calls }
  end

  describe "1. Prepared statement retry restrictions on SQLSTATE 0A000 and 26000" do
    it "does not retry unrelated SQLSTATE 0A000 errors on preparable SELECT statements" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE SEQUENCE #{schema}.side_effect_seq")
        connection.exec(<<~SQL)
          CREATE FUNCTION #{schema}.fail_feature_not_supported() RETURNS integer LANGUAGE plpgsql AS $$
          BEGIN
            PERFORM nextval('#{schema}.side_effect_seq');
            RAISE EXCEPTION 'custom unsupported feature' USING ERRCODE = '0A000';
          END;
          $$
        SQL

        adapter = ValueRecord::Adapter.from_connection(connection)
        expect(connection).to receive(:exec_prepared).once.and_call_original

        expect do
          adapter.execute("SELECT #{schema}.fail_feature_not_supported()", category: :select, preparable: true)
        end.to raise_error(ValueRecord::StatementError) do |error|
          expect(error.sqlstate).to eq("0A000")
        end

        seq_value = connection.exec("SELECT last_value FROM #{schema}.side_effect_seq").getvalue(0, 0).to_i
        expect(seq_value).to eq(1)
        adapter.close
      end
    end

    it "does not retry cached-plan invalidation (0A000) for write categories, evicts the stale entry, and re-raises" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        adapter = ValueRecord::Adapter.from_connection(connection)

        insert_sql = "INSERT INTO #{schema}.items (name) VALUES ($1) RETURNING *"
        update_sql = "UPDATE #{schema}.items SET name = $1 WHERE id = $2 RETURNING *"
        delete_sql = "DELETE FROM #{schema}.items WHERE id = $1 RETURNING *"

        first_id = adapter.execute(insert_sql, ["initial"], category: :insert, preparable: true).rows.first.first
        adapter.execute(update_sql, ["updated", first_id], category: :update, preparable: true)
        second_id = adapter.execute(insert_sql, ["to-delete"], category: :insert, preparable: true).rows.first.first
        adapter.execute(delete_sql, [second_id], category: :delete, preparable: true)

        connection.exec("ALTER TABLE #{schema}.items ADD COLUMN extra TEXT DEFAULT 'ok'")

        # INSERT with category: :insert must not retry, must evict stale entry, and next call succeeds.
        exec_calls = track_exec_prepared(connection)
        expect do
          adapter.execute(insert_sql, ["after-ddl"], category: :insert, preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(1)

        retried_by_caller = adapter.execute(insert_sql, ["caller-retry"], category: :insert, preparable: true)
        expect(retried_by_caller.rows.first[1..2]).to eq(["caller-retry", "ok"])
        expect(exec_calls.call).to eq(2)

        # UPDATE with category: :update must not retry.
        expect do
          adapter.execute(update_sql, ["updated-2", first_id], category: :update, preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(3)

        # DELETE with category: :delete must not retry.
        expect do
          adapter.execute(delete_sql, [first_id], category: :delete, preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(4)

        # execute_raw with category: :insert must also not retry.
        connection.exec("ALTER TABLE #{schema}.items ADD COLUMN note TEXT DEFAULT 'v2'")
        expect do
          adapter.execute_raw(insert_sql, ["raw-insert"], category: :insert, preparable: true) { |res| res.ntuples }
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(5)

        adapter.close
      end
    end

    it "does not retry cached-plan invalidation (0A000) for non-read categories or write/CTE SQL with nil category" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        connection.exec("INSERT INTO #{schema}.items (name) VALUES ('seed')")
        adapter = ValueRecord::Adapter.from_connection(connection)

        select_sql = "SELECT * FROM #{schema}.items"
        insert_sql = "INSERT INTO #{schema}.items (name) VALUES ($1) RETURNING *"
        cte_sql = "WITH ins AS (INSERT INTO #{schema}.items (name) VALUES ($1) RETURNING *) SELECT * FROM ins"

        adapter.execute(select_sql, category: :other, preparable: true)
        adapter.execute(insert_sql, ["a"], preparable: true)
        adapter.execute(cte_sql, ["b"], preparable: true)

        connection.exec("ALTER TABLE #{schema}.items ADD COLUMN extra TEXT DEFAULT 'x'")

        exec_calls = track_exec_prepared(connection)
        expect do
          adapter.execute(select_sql, category: :other, preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(1)

        expect do
          adapter.execute(insert_sql, ["c"], preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(2)

        expect do
          adapter.execute(cte_sql, ["d"], preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("0A000") }
        expect(exec_calls.call).to eq(3)

        adapter.close
      end
    end

    it "does not retry SQLSTATE 26000 for write categories but evicts the stale entry" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        adapter = ValueRecord::Adapter.from_connection(connection)
        insert_sql = "INSERT INTO #{schema}.items (name) VALUES ($1) RETURNING id"

        adapter.execute(insert_sql, ["first"], category: :insert, preparable: true)
        connection.exec("DEALLOCATE ALL")

        exec_calls = track_exec_prepared(connection)
        expect do
          adapter.execute(insert_sql, ["second"], category: :insert, preparable: true)
        end.to raise_error(ValueRecord::StatementError) { |e| expect(e.sqlstate).to eq("26000") }
        expect(exec_calls.call).to eq(1)

        # Stale entry was evicted, so a new caller attempt prepares fresh and succeeds.
        rows = adapter.execute(insert_sql, ["third"], category: :insert, preparable: true).rows
        expect(rows.length).to eq(1)
        expect(exec_calls.call).to eq(2)
        adapter.close
      end
    end

    it "still retries cached-plan invalidation (0A000) and invalid statement name (26000) for read-only categories" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        connection.exec("INSERT INTO #{schema}.items (name) VALUES ('alpha')")
        adapter = ValueRecord::Adapter.from_connection(connection)

        select_sql = "SELECT * FROM #{schema}.items"
        expect(adapter.execute(select_sql, category: :select, preparable: true).rows.first.last).to eq("alpha")

        connection.exec("ALTER TABLE #{schema}.items ADD COLUMN tag TEXT DEFAULT 'v1'")
        expect(adapter.execute(select_sql, category: :select, preparable: true).rows.first.last).to eq("v1")

        # Schema category (via schema: true) also retries cleanly.
        connection.exec("ALTER TABLE #{schema}.items ADD COLUMN tag2 TEXT DEFAULT 'v2'")
        expect(adapter.execute(select_sql, schema: true, preparable: true).rows.first.last).to eq("v2")

        # 26000 (DEALLOCATE ALL) on :select retries cleanly.
        connection.exec("DEALLOCATE ALL")
        expect(adapter.execute(select_sql, category: :select, preparable: true).rows.first.last).to eq("v2")

        adapter.close
      end
    end
  end

  describe "1b. session_reset! after the owner of a borrowed connection resets its session" do
    it "prepares again for a write inside a transaction after DISCARD ALL" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        adapter = ValueRecord::Adapter.from_connection(connection)
        insert_sql = "INSERT INTO #{schema}.items (name) VALUES ($1) RETURNING id"
        insert = ->(name) { adapter.execute(insert_sql, [name], category: :insert, preparable: true) }
        insert.call("first")

        connection.exec("DISCARD ALL")
        adapter.session_reset!(connection)

        adapter.transaction { expect(insert.call("second").rows.length).to eq(1) }
        adapter.close
      end
    end

    it "reads the search path again and restores the float precision" do
      with_isolated_schema do |connection, schema|
        connection.exec("SET extra_float_digits = 0")
        adapter = ValueRecord::Adapter.from_connection(connection)
        read = -> { adapter.execute("SELECT 0.1::float8 + 0.2::float8", category: :select).rows.first.first.to_s }
        precise = read.call
        adapter.mark_search_path_dirty!(connection)
        connection.exec("SET search_path TO #{schema}")
        expect(adapter.search_path_key).to include(schema)

        connection.exec("DISCARD ALL")
        connection.exec("SET extra_float_digits = 0")
        adapter.session_reset!(connection)

        expect(read.call).to eq(precise)
        expect(adapter.search_path_key).not_to include(schema)
        adapter.close
      end
    end

    it "accepts a connection that the adapter has not used" do
      with_isolated_schema do |connection, _schema|
        adapter = ValueRecord::Adapter.from_connection(connection)
        expect { adapter.session_reset!(connection) }.not_to raise_error
        adapter.close
      end
    end
  end

  describe "2. Raw DateTime bind encoding with fractional seconds and UTC normalization" do
    it "encodes DateTime identically to Time in UTC with 6-digit fractional seconds while keeping Date unchanged" do
      connection = instance_double(PG::Connection, finished?: false)
      adapter = ValueRecord::Adapter.from_connection(connection)
      result = instance_double(PG::Result, nfields: 0, ntuples: 0, cmd_tuples: 0, clear: nil)

      dt_plus = DateTime.new(2020, 1, 1, 10, 0, Rational(1, 2), "+05:00")
      time_plus = Time.new(2020, 1, 1, 10, 0, Rational(1, 2), "+05:00")
      dt_minus = DateTime.new(2020, 1, 1, 2, 30, Rational(123_456, 1_000_000), "-04:30")
      dt_sub_usec = DateTime.new(2020, 1, 1, 10, 0, Rational(9_999_999, 10_000_000), "+05:00")
      dt_historical = DateTime.new(1500, 6, 15, 10, 0, Rational(1, 4), "+05:00")
      plain_date = Date.new(2020, 1, 1)

      expect(connection).to receive(:exec_params).with(
        "SELECT $1, $2, $3, $4, $5, $6",
        [
          "2020-01-01T05:00:00.500000Z",
          "2020-01-01T05:00:00.500000Z",
          "2020-01-01T07:00:00.123456Z",
          "2020-01-01T05:00:00.999999Z",
          "1500-06-15T05:00:00.250000Z",
          "2020-01-01"
        ]
      ).once.and_return(result)

      adapter.execute(
        "SELECT $1, $2, $3, $4, $5, $6",
        [dt_plus, time_plus, dt_minus, dt_sub_usec, dt_historical, plain_date]
      )
    end

    it "matches exact UTC boundaries with fractional seconds on both timestamp and timestamptz columns in PostgreSQL" do
      with_isolated_schema do |connection, schema|
        connection.exec(<<~SQL)
          CREATE TABLE #{schema}.events (
            id INTEGER PRIMARY KEY,
            ts TIMESTAMP WITHOUT TIME ZONE NOT NULL,
            tstz TIMESTAMP WITH TIME ZONE NOT NULL
          )
        SQL
        connection.exec(<<~SQL)
          INSERT INTO #{schema}.events (id, ts, tstz) VALUES
            (1, '2020-01-01 05:00:00.250000', '2020-01-01 05:00:00.250000+00'),
            (2, '2020-01-01 05:00:00.500000', '2020-01-01 05:00:00.500000+00'),
            (3, '2020-01-01 05:00:00.750000', '2020-01-01 05:00:00.750000+00')
        SQL

        adapter = ValueRecord::Adapter.from_connection(connection)
        boundary_dt = DateTime.new(2020, 1, 1, 10, 0, Rational(1, 2), "+05:00")
        boundary_time = Time.new(2020, 1, 1, 10, 0, Rational(1, 2), "+05:00")

        expect(adapter.execute("SELECT id FROM #{schema}.events WHERE ts = $1 ORDER BY id", [boundary_dt]).rows).to eq([[2]])
        expect(adapter.execute("SELECT id FROM #{schema}.events WHERE tstz = $1 ORDER BY id", [boundary_dt]).rows).to eq([[2]])
        expect(adapter.execute("SELECT id FROM #{schema}.events WHERE ts > $1 ORDER BY id", [boundary_dt]).rows).to eq([[3]])
        expect(adapter.execute("SELECT id FROM #{schema}.events WHERE tstz > $1 ORDER BY id", [boundary_dt]).rows).to eq([[3]])

        # Verify raw SqlExpression predicates on a Record model match Time behavior identically.
        event_model = Class.new(ValueRecord::Record)
        event_model.table_name = "#{schema}.events"
        event_model.adapter = adapter

        dt_ts_ids = event_model.where(ValueRecord::SqlExpression.new("ts >= ?", boundary_dt)).order(:id).pluck(:id)
        time_ts_ids = event_model.where(ValueRecord::SqlExpression.new("ts >= ?", boundary_time)).order(:id).pluck(:id)
        dt_tstz_ids = event_model.where(ValueRecord::SqlExpression.new("tstz >= ?", boundary_dt)).order(:id).pluck(:id)
        time_tstz_ids = event_model.where(ValueRecord::SqlExpression.new("tstz >= ?", boundary_time)).order(:id).pluck(:id)

        expect(dt_ts_ids).to eq([2, 3])
        expect(dt_ts_ids).to eq(time_ts_ids)
        expect(dt_tstz_ids).to eq([2, 3])
        expect(dt_tstz_ids).to eq(time_tstz_ids)

        adapter.close
      end
    end
  end

  describe "3. Fair FIFO waiter queue in ConnectionPool" do
    def build_fake_connection_class
      Class.new do
        attr_reader :closed

        def initialize
          @closed = false
        end

        def closed?
          @closed
        end

        def close
          @closed = true
        end
      end
    end

    it "prevents a busy thread looping on checkout from starving a waiting thread into ConnectionTimeoutError" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 0.25)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      busy_started = Queue.new
      stop_busy = false
      busy_iterations = 0

      busy_thread = spawn_quiet_thread do
        until stop_busy
          pool.with_connection do
            busy_iterations += 1
            busy_started << true if busy_iterations == 1
            # Hold briefly inside the block, then immediately re-enter with_connection without sleeping outside.
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.005
            nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
          end
        end
      end

      expect(busy_started.pop(timeout: 5)).to be(true)

      # Multiple waiters arriving while busy_thread loops aggressively must all acquire promptly without timing out.
      waiter_results = 3.times.map do |idx|
        spawn_quiet_thread do
          pool.with_connection { idx }
        end
      end

      expect(waiter_results.map(&:value)).to eq([0, 1, 2])
    ensure
      stop_busy = true
      busy_thread&.join(5)
      pool&.close
    end

    it "grants connections to waiting threads in strict FIFO arrival order" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 5.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      holder_entered = Queue.new
      release_holder = Queue.new
      order = []
      order_mutex = Mutex.new

      holder = spawn_quiet_thread do
        pool.with_connection do
          holder_entered << true
          release_holder.pop(timeout: 5)
        end
      end

      expect(holder_entered.pop(timeout: 5)).to be(true)

      waiters = (1..4).map do |id|
        started = Queue.new
        thread = spawn_quiet_thread do
          started << true
          pool.with_connection do
            order_mutex.synchronize { order << id }
          end
        end
        expect(started.pop(timeout: 5)).to be(true)
        Thread.pass until thread.status == "sleep"
        thread
      end

      release_holder << true
      holder.value
      waiters.each(&:value)

      expect(order).to eq([1, 2, 3, 4])
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
    ensure
      pool&.close
    end

    it "allows re-entrant checkout by the owning fiber even when other threads are waiting" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      holder_entered = Queue.new
      waiter_queued = Queue.new
      reentrant_ok = nil

      holder = spawn_quiet_thread do
        pool.with_connection do |outer|
          holder_entered << true
          expect(waiter_queued.pop(timeout: 5)).to be(true)
          reentrant_ok = pool.with_connection { |inner| inner.equal?(outer) }
        end
      end

      expect(holder_entered.pop(timeout: 5)).to be(true)

      waiter = spawn_quiet_thread do
        pool.with_connection { :waiter_acquired }
      end
      Thread.pass until waiter.status == "sleep"
      waiter_queued << true

      holder.value
      expect(reentrant_ok).to be(true)
      expect(waiter.value).to eq(:waiter_acquired)
    ensure
      pool&.close
    end

    it "removes a timed-out or killed head waiter cleanly and wakes the next waiter" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      holder_entered = Queue.new
      release_holder = Queue.new

      holder = spawn_quiet_thread do
        pool.with_connection do
          holder_entered << true
          release_holder.pop(timeout: 5)
        end
      end
      expect(holder_entered.pop(timeout: 5)).to be(true)

      head_waiter = spawn_quiet_thread do
        pool.with_connection { :should_be_killed }
      end
      Thread.pass until head_waiter.status == "sleep"

      second_waiter = spawn_quiet_thread do
        pool.with_connection { :second_won }
      end
      Thread.pass until second_waiter.status == "sleep"

      head_waiter.kill
      head_waiter.join(5)

      release_holder << true
      holder.value
      expect(second_waiter.value).to eq(:second_won)
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
    ensure
      pool&.close
    end

    it "wakes all queued waiters with ConnectionClosedError when the pool is closed" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 5.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      holder_entered = Queue.new
      release_holder = Queue.new

      holder = spawn_quiet_thread do
        pool.with_connection do
          holder_entered << true
          release_holder.pop(timeout: 5)
        end
      end
      expect(holder_entered.pop(timeout: 5)).to be(true)

      waiters = 2.times.map do
        thread = spawn_quiet_thread do
          pool.with_connection { :unreachable }
        rescue => error
          error
        end
        Thread.pass until thread.status == "sleep"
        thread
      end

      pool.close
      errors = waiters.map(&:value)
      expect(errors).to all(be_instance_of(ValueRecord::ConnectionClosedError))

      release_holder << true
      holder.value
    ensure
      pool&.close
    end

    it "wakes multiple queued waiters cleanly when multiple pooled slots free up" do
      fake_connection_class = build_fake_connection_class
      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 2, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: ->(_) { fake_connection_class.new })

      holders_entered = Queue.new
      release_holders = Queue.new

      holders = 2.times.map do
        spawn_quiet_thread do
          pool.with_connection do
            holders_entered << true
            release_holders.pop(timeout: 5)
          end
        end
      end
      2.times { expect(holders_entered.pop(timeout: 5)).to be(true) }

      waiters = 2.times.map do |idx|
        thread = spawn_quiet_thread do
          pool.with_connection { idx }
        end
        Thread.pass until thread.status == "sleep"
        thread
      end

      2.times { release_holders << true }
      holders.each(&:value)
      expect(waiters.map(&:value)).to eq([0, 1])
      expect(pool.stats).to eq(size: 2, checked_out: 0, idle: 2, pool_size: 2)
    ensure
      pool&.close
    end
  end

  describe "4. ConnectionPool#checkin cleanup when thread is killed during alive? health check" do
    it "always removes the owner, discards the connection, and wakes waiters when killed during alive?" do
      in_alive = Queue.new
      created_connections = []
      slow_connection_class = Class.new do
        attr_reader :closed

        def initialize(in_alive_queue, block_in_alive:)
          @in_alive_queue = in_alive_queue
          @block_in_alive = block_in_alive
          @closed = false
        end

        def alive?
          if @block_in_alive
            @in_alive_queue << true
            sleep 10
          end
          true
        end

        def closed?
          @closed
        end

        def close
          @closed = true
        end
      end

      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 1.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: lambda { |_|
        conn = slow_connection_class.new(in_alive, block_in_alive: created_connections.empty?)
        created_connections << conn
        conn
      })

      holder = spawn_quiet_thread do
        pool.with_connection { :done }
      end

      expect(in_alive.pop(timeout: 5)).to be(true)

      waiter = spawn_quiet_thread do
        pool.with_connection { |conn| conn }
      end
      Thread.pass until waiter.status == "sleep"

      holder.kill
      holder.join(5)

      # Waiter must immediately acquire a fresh connection without waiting for GC or timing out.
      acquired = waiter.value
      expect(acquired).to equal(created_connections[1])
      expect(created_connections[0].closed?).to be(true)
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
    ensure
      pool&.close
    end

    it "releases slot and closes a live PG::Connection when the checking-in thread is killed during alive?" do
      in_alive = Queue.new
      first_conn = nil
      count = 0

      config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
      pool = ValueRecord::ConnectionPool.new(config, connector: lambda { |_|
        conn = TestSupport::TestDatabase.connect
        count += 1
        if count == 1
          first_conn = conn
          conn.define_singleton_method(:alive?) do
            in_alive << true
            sleep 10
          end
        end
        conn
      })

      holder = spawn_quiet_thread do
        pool.with_connection do |conn|
          result = conn.exec("SELECT 1")
          result.clear
        end
      end

      expect(in_alive.pop(timeout: 5)).to be(true)

      waiter = spawn_quiet_thread do
        pool.with_connection do |conn|
          result = conn.exec("SELECT 42")
          value = result.getvalue(0, 0).to_i
          result.clear
          [conn.backend_pid, value]
        end
      end
      Thread.pass until waiter.status == "sleep"

      first_pid = first_conn.backend_pid
      holder.kill
      holder.join(5)

      waiter_pid, waiter_value = waiter.value
      expect(waiter_value).to eq(42)
      expect(waiter_pid).not_to eq(first_pid)
      expect(first_conn).to be_finished
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
    ensure
      pool&.close
    end
  end
end
