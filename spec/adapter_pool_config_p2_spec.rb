# frozen_string_literal: true

require "date"
require "spec_helper"
require "support/test_database"
require "timeout"
require "uri"
require "value_record"

RSpec.describe "Adapter, ConnectionPool, Instrumentation, and Config P2 hardening" do
  before(:context) { TestSupport::TestDatabase.setup! }

  def test_dbname
    ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")
  end

  def with_isolated_schema
    schema = "vr_p2_#{Process.pid}_#{rand(100_000..999_999)}"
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

  describe "1. PreparedStatementCache#prepare clears PG::Result" do
    it "clears the PG::Result returned by connection.prepare on execute and execute_raw" do
      TestSupport::TestDatabase.connect do |connection|
        prepared_results = []
        original_prepare = connection.method(:prepare)
        allow(connection).to receive(:prepare) do |name, sql|
          res = original_prepare.call(name, sql)
          prepared_results << res
          res
        end

        adapter = ValueRecord::Adapter.from_connection(connection)
        expect(adapter.execute("SELECT $1::int AS a", [42], preparable: true).rows).to eq([[42]])
        raw_val = adapter.execute_raw("SELECT $1::int AS b", [99], preparable: true) { |res| res.getvalue(0, 0).to_i }
        expect(raw_val).to eq(99)

        expect(prepared_results.size).to eq(2)
        expect(prepared_results).to all(be_a(PG::Result).and(be_cleared))

        adapter.close
      end
    end

    it "handles a prepare return value that does not respond to #clear without raising" do
      TestSupport::TestDatabase.connect do |connection|
        original_prepare = connection.method(:prepare)
        allow(connection).to receive(:prepare) do |name, sql|
          original_prepare.call(name, sql)&.clear
          Object.new
        end

        adapter = ValueRecord::Adapter.from_connection(connection)
        expect(adapter.execute("SELECT $1::int", [7], preparable: true).rows).to eq([[7]])
        adapter.close
      end
    end
  end

  describe "2. Normalize raw pre-1582 Date binds to Gregorian calendar in Adapter#encode" do
    it "encodes pre-1582 Julian, BC, >9999, and modern Dates in Gregorian ISO format while leaving DateTime intact" do
      connection = instance_double(PG::Connection, finished?: false)
      adapter = ValueRecord::Adapter.from_connection(connection)
      result = instance_double(PG::Result, nfields: 0, ntuples: 0, cmd_tuples: 0, clear: nil)

      julian_date = Date.new(1500, 3, 1)
      gregorian_date = Date.new(1500, 3, 11, Date::GREGORIAN)
      year_zero_bc = Date.new(0, 1, 1, Date::GREGORIAN)
      older_bc = Date.new(-44, 3, 15, Date::GREGORIAN)
      far_future = Date.new(12_000, 5, 6, Date::GREGORIAN)
      modern_date = Date.new(2025, 4, 15)
      datetime_val = DateTime.new(1500, 6, 15, 10, 0, 0, "+00:00")

      expect(connection).to receive(:exec_params).with(
        "SELECT $1, $2, $3, $4, $5, $6, $7",
        [
          "1500-03-11",
          "1500-03-11",
          "0001-01-01 BC",
          "0045-03-15 BC",
          "12000-05-06",
          "2025-04-15",
          "1500-06-15T10:00:00.000000Z"
        ]
      ).once.and_return(result)

      adapter.execute(
        "SELECT $1, $2, $3, $4, $5, $6, $7",
        [julian_date, gregorian_date, year_zero_bc, older_bc, far_future, modern_date, datetime_val]
      )
    end

    it "matches typed where and raw SqlExpression queries for pre-1582, BC, and >9999 Dates in PostgreSQL" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.historical_events (id BIGSERIAL PRIMARY KEY, happened_on DATE NOT NULL)")
        adapter = ValueRecord::Adapter.from_connection(connection)

        event_model = Class.new(ValueRecord::Record)
        event_model.table_name = "#{schema}.historical_events"
        event_model.adapter = adapter

        dates = [
          Date.new(1500, 3, 1),
          Date.new(0, 1, 1, Date::GREGORIAN),
          Date.new(-44, 3, 15, Date::GREGORIAN),
          Date.new(12_000, 5, 6, Date::GREGORIAN)
        ]

        created = dates.map { |d| event_model.create!(happened_on: d) }

        dates.zip(created).each do |date, record|
          typed_ids = event_model.where(happened_on: date).pluck(:id)
          raw_ids = event_model.where(ValueRecord::SqlExpression.new("happened_on = ?", date)).pluck(:id)
          exec_ids = adapter.execute("SELECT id FROM #{schema}.historical_events WHERE happened_on = $1", [date]).rows.flatten

          expect(typed_ids).to eq([record.id])
          expect(raw_ids).to eq([record.id])
          expect(exec_ids).to eq([record.id])
        end

        adapter.close
      end
    end
  end

  describe "3. Do not classify PG::UnableToSend parameter-limit (>65,535 binds) errors as ConnectionError" do
    it "translates PG::UnableToSend parameter-limit errors to InvalidStatementError while keeping socket errors as ConnectionError" do
      connection = instance_double(PG::Connection, finished?: false)
      adapter = ValueRecord::Adapter.from_connection(connection)

      [
        "PQsendQueryParams number of parameters must be between 0 and 65535\n",
        "PQsendQueryPrepared number of parameters must be between 0 and 65535\n"
      ].each do |msg|
        allow(connection).to receive(:exec_params).and_raise(PG::UnableToSend.new(msg))
        expect { adapter.execute("SELECT 1") }.to raise_error(ValueRecord::InvalidStatementError) do |error|
          expect(error).to be_a(ValueRecord::StatementError)
          expect(error).not_to be_a(ValueRecord::ConnectionError)
        end
      end

      allow(connection).to receive(:exec_params).and_raise(PG::UnableToSend.new("could not send data to server: Broken pipe"))
      expect { adapter.execute("SELECT 1") }.to raise_error(ValueRecord::ConnectionError)
    end

    it "raises InvalidStatementError (not ConnectionError) on live PostgreSQL with 65,536 binds and keeps the connection healthy" do
      with_isolated_schema do |connection, schema|
        connection.exec("CREATE TABLE #{schema}.items (id INTEGER PRIMARY KEY)")
        connection.exec("INSERT INTO #{schema}.items (id) VALUES (1)")
        adapter = ValueRecord::Adapter.from_connection(connection)

        item_model = Class.new(ValueRecord::Record)
        item_model.table_name = "#{schema}.items"
        item_model.adapter = adapter

        expect {
          adapter.execute("SELECT $1::int", Array.new(65_536, 1))
        }.to raise_error(ValueRecord::InvalidStatementError) do |error|
          expect(error).not_to be_a(ValueRecord::ConnectionError)
          expect(error.cause).to be_a(PG::UnableToSend)
        end

        expect {
          item_model.where(id: (1..65_536).to_a).to_a
        }.to raise_error(ValueRecord::InvalidStatementError) do |error|
          expect(error).not_to be_a(ValueRecord::ConnectionError)
        end

        # Connection must remain completely healthy and usable.
        expect(adapter.execute("SELECT id FROM #{schema}.items").rows).to eq([[1]])
        adapter.close
      end
    end
  end

  describe "4. Preserve valid PostgreSQL constraint names containing $, -, spaces, or non-ASCII chars" do
    it "preserves hyphen, dollar, space, and UTF-8 constraint names on live PostgreSQL violations" do
      with_isolated_schema do |connection, schema|
        adapter = ValueRecord::Adapter.from_connection(connection)
        names = [
          "users-email-uq",
          "uq$email",
          "my constraint",
          "café_制約-1$x"
        ]

        names.each_with_index do |constraint_name, idx|
          table = "#{schema}.c_test_#{idx}"
          quoted = adapter.quote_ident(constraint_name)
          connection.exec("CREATE TABLE #{table} (val TEXT NOT NULL, CONSTRAINT #{quoted} UNIQUE (val))")
          adapter.execute("INSERT INTO #{table} (val) VALUES ($1)", ["dup"])

          expect {
            adapter.execute("INSERT INTO #{table} (val) VALUES ($1)", ["dup"])
          }.to raise_error(ValueRecord::UniqueViolation) do |error|
            expect(error.sqlstate).to eq("23505")
            expect(error.constraint_name).to eq(constraint_name)
            expect(error.message).to include("constraint: #{constraint_name}")
          end
        end

        adapter.close
      end
    end

    it "still drops unsafe or overlong constraint names (NUL, control chars, >63 bytes, invalid UTF-8, email-like)" do
      connection = instance_double(PG::Connection, finished?: false)
      adapter = ValueRecord::Adapter.from_connection(connection)

      unsafe_names = [
        "",
        "   ",
        "bad\0name",
        "bad\nname",
        "bad\rname",
        "bad\tname",
        "a" * 64,
        "secret-bind-99@example.com",
        (+"bad\xFFname").force_encoding(Encoding::UTF_8)
      ]

      unsafe_names.each do |bad_name|
        pg_result = instance_double(PG::Result, clear: nil)
        allow(pg_result).to receive(:error_field).with(PG::PG_DIAG_SQLSTATE).and_return("23505")
        allow(pg_result).to receive(:error_field).with(PG::PG_DIAG_CONSTRAINT_NAME).and_return(bad_name)
        failure = PG::UniqueViolation.new("err", result: pg_result)
        allow(connection).to receive(:exec_params).and_raise(failure)

        expect { adapter.execute("SELECT 1") }.to raise_error(ValueRecord::UniqueViolation) do |error|
          expect(error.constraint_name).to be_nil
          expect(error.message).to eq("PostgreSQL unique violation (SQLSTATE 23505)")
        end
      end
    end
  end

  describe "5. Preserve full integer precision in Adapter#encode_rational for non-terminating high-magnitude Rationals" do
    it "preserves all integer digits plus 38 fractional digits for large non-terminating Rationals" do
      connection = instance_double(PG::Connection, finished?: false)
      adapter = ValueRecord::Adapter.from_connection(connection)
      result = instance_double(PG::Result, nfields: 0, ntuples: 0, cmd_tuples: 0, clear: nil)

      large_pos = Rational(10**50, 3)
      large_neg = Rational(-10**50, 3)
      large_plus_one = Rational(10**50 + 1, 3)
      small_non_term = Rational(1, 3)

      captured = nil
      allow(connection).to receive(:exec_params) do |_sql, binds|
        captured = binds
        result
      end

      adapter.execute("SELECT $1, $2, $3, $4", [large_pos, large_neg, large_plus_one, small_non_term])

      expect(captured[0]).to eq("#{"3" * 50}.#{"3" * 38}")
      expect(captured[1]).to eq("-#{"3" * 50}.#{"3" * 38}")
      expect(captured[2]).to eq("#{"3" * 50}.#{"6" * 37}7")
      expect(captured[3]).to start_with("0.#{"3" * 38}")
    end

    it "round-trips the full 50-digit integer part of Rational(10**50, 3) through PostgreSQL numeric" do
      TestSupport::TestDatabase.connect do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        row = adapter.execute(
          "SELECT trunc($1::numeric)::text, $1::numeric::text",
          [Rational(10**50, 3)]
        ).rows.first

        expect(row[0]).to eq("3" * 50)
        expect(row[1]).to eq("#{"3" * 50}.#{"3" * 38}")
        adapter.close
      end
    end
  end

  describe "6. Do not suppress asynchronous application exceptions during ConnectionPool#checkin health check" do
    def build_slow_alive_connection_class
      Class.new do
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
    end

    it "propagates asynchronous RuntimeError and Timeout::Error raised during checkin alive? while cleaning up the pool" do
      [RuntimeError, Timeout::Error].each do |error_class|
        in_alive = Queue.new
        created = []
        conn_class = build_slow_alive_connection_class

        config = ValueRecord::Config.new(dbname: test_dbname, pool_size: 1, checkout_timeout: 2.0)
        pool = ValueRecord::ConnectionPool.new(config, connector: lambda { |_|
          conn = conn_class.new(in_alive, block_in_alive: created.empty?)
          created << conn
          conn
        })

        begin
          holder = spawn_quiet_thread do
            pool.with_connection { :ok }
          end

          expect(in_alive.pop(timeout: 5)).to be(true)

          waiter = spawn_quiet_thread do
            pool.with_connection { |conn| conn }
          end
          Thread.pass until waiter.status == "sleep"

          holder.raise(error_class, "cancel")

          expect { holder.value }.to raise_error(error_class, "cancel")
          expect(waiter.value).to equal(created[1])
          expect(created[0]).to be_closed
          expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
        ensure
          pool.close
        end
      end
    end

    it "propagates asynchronous RuntimeError during live PG::Connection checkin alive? and discards the connection" do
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
          conn.exec("SELECT 1")&.clear
          :ok
        end
      end

      expect(in_alive.pop(timeout: 5)).to be(true)

      waiter = spawn_quiet_thread do
        pool.with_connection do |conn|
          res = conn.exec("SELECT 77")
          val = res.getvalue(0, 0).to_i
          res.clear
          [conn.backend_pid, val]
        end
      end
      Thread.pass until waiter.status == "sleep"

      first_pid = first_conn.backend_pid
      holder.raise(RuntimeError, "cancel")

      expect { holder.value }.to raise_error(RuntimeError, "cancel")
      waiter_pid, waiter_val = waiter.value
      expect(waiter_val).to eq(77)
      expect(waiter_pid).not_to eq(first_pid)
      expect(first_conn).to be_finished
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
    ensure
      pool&.close
    end

    it "still catches expected PG::Error, IOError, and SystemCallError during checkin and discards the broken connection" do
      [PG::ConnectionBad.new("lost"), IOError.new("closed stream"), Errno::EPIPE.new].each do |driver_error|
        created = []
        conn_class = Class.new do
          define_method(:initialize) do |err|
            @err = err
            @closed = false
          end

          define_method(:alive?) do
            raise @err if @err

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
          conn = conn_class.new(created.empty? ? driver_error : nil)
          created << conn
          conn
        })

        begin
          expect(pool.with_connection { :ok }).to eq(:ok)
          expect(created[0]).to be_closed
          expect(pool.stats).to eq(size: 0, checked_out: 0, idle: 0, pool_size: 1)
          expect(pool.with_connection { |conn| conn }).to equal(created[1])
        ensure
          pool.close
        end
      end
    end
  end

  describe "7. Set DateStyle = ISO on pooled connections" do
    it "forces ISO DateStyle on pooled connections despite PGOPTIONS=datestyle=SQL,DMY and reads timestamptz cleanly" do
      previous_pgoptions = ENV["PGOPTIONS"]
      ENV["PGOPTIONS"] = "-c datestyle=SQL,DMY -c work_mem=8MB"
      adapter = ValueRecord::Adapter.from_config(
        TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 1)
      )
      begin
        datestyle = adapter.execute("SHOW datestyle").rows.first.first
        work_mem = adapter.execute("SHOW work_mem").rows.first.first
        expect(datestyle).to start_with("ISO")
        expect(work_mem).to eq("8MB")

        adapter.execute(<<~SQL)
          CREATE TEMP TABLE ds_events (
            id SERIAL PRIMARY KEY,
            happened_at TIMESTAMPTZ NOT NULL,
            happened_on DATE NOT NULL
          )
        SQL

        event_model = Class.new(ValueRecord::Record)
        event_model.table_name = :ds_events
        event_model.adapter = adapter

        ts = Time.utc(2025, 4, 15, 12, 34, 56, 123_456)
        dt = Date.new(2025, 4, 15)
        created = event_model.create!(happened_at: ts, happened_on: dt)
        loaded = event_model.find(created.id)

        expect(loaded.happened_at).to eq(ts)
        expect(loaded.happened_on).to eq(dt)
      ensure
        adapter.close
        ENV["PGOPTIONS"] = previous_pgoptions
      end
    end

    it "forces ISO DateStyle when database-level default DateStyle is non-ISO (Postgres, MDY)" do
      db = test_dbname
      admin = TestSupport::TestDatabase.connect
      begin
        admin.exec("ALTER DATABASE #{admin.quote_ident(db)} SET DateStyle = 'Postgres, MDY'")

        adapter = ValueRecord::Adapter.from_config(
          TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 1)
        )
        begin
          expect(adapter.execute("SHOW datestyle").rows.first.first).to start_with("ISO")
          adapter.execute("CREATE TEMP TABLE db_ds_events (id SERIAL PRIMARY KEY, created_at TIMESTAMPTZ NOT NULL)")

          model = Class.new(ValueRecord::Record)
          model.table_name = :db_ds_events
          model.adapter = adapter

          ts = Time.utc(2025, 11, 20, 8, 15, 30, 500_000)
          record = model.create!(created_at: ts)
          expect(model.find(record.id).created_at).to eq(ts)
        ensure
          adapter.close
        end
      ensure
        admin.exec("ALTER DATABASE #{admin.quote_ident(db)} RESET DateStyle") unless admin.finished?
        admin.close unless admin.finished?
      end
    end
  end

  describe "8. Do not classify anonymous exception classes as succeeded? in Instrumentation::QueryEvent" do
    it "records a non-nil frozen String error_class and failed?=true / succeeded?=false for anonymous exceptions" do
      anon_error_class = Class.new(StandardError)
      expect(anon_error_class.name).to be_nil

      bus = ValueRecord::Instrumentation::Bus.new
      events = []
      bus.subscribe { |event| events << event }

      expect {
        bus.instrument("SELECT 1", 0, :select) { raise anon_error_class, "boom" }
      }.to raise_error(anon_error_class, "boom")

      expect {
        bus.instrument_raw("SELECT 2", 0, :select) { |_| raise anon_error_class, "raw boom" }
      }.to raise_error(anon_error_class, "raw boom")

      expect(events.size).to eq(2)
      events.each do |event|
        expect(event.error_class).to be_a(String).and be_frozen
        expect(event.error_class).not_to be_empty
        expect(event).to be_failed
        expect(event).not_to be_succeeded
      end
    end

    it "marks anonymous exceptions raised inside Adapter#execute_raw as failed QueryEvents" do
      anon_error_class = Class.new(StandardError)
      TestSupport::TestDatabase.connect do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        events = []
        adapter.subscribe { |event| events << event }

        expect {
          adapter.execute_raw("SELECT 1") { |_res| raise anon_error_class, "block failed" }
        }.to raise_error(anon_error_class, "block failed")

        expect(events.size).to eq(1)
        event = events.first
        expect(event.error_class).to be_a(String).and be_frozen
        expect(event.error_class).not_to be_empty
        expect(event).to be_failed
        expect(event).not_to be_succeeded
        adapter.close
      end
    end
  end

  describe "9. Accept URI objects or raise ConfigurationError instead of NoMethodError in Config.new(url:)" do
    it "accepts URI::Generic objects for postgres:// and postgresql:// URLs identically to String URLs" do
      basic = ValueRecord::Config.new(url: URI.parse("postgresql://localhost/postgres"))
      expect(basic.to_pg_params).to eq(
        host: "localhost", dbname: "postgres", connect_timeout: 5, application_name: "value_record"
      )

      full_uri = URI.parse("postgres://user:top%40secret@localhost:5432/my%20db?sslmode=require&connect_timeout=3")
      full = ValueRecord::Config.new(url: full_uri, host: "override")
      expect(full.to_pg_params).to eq(
        host: "override", port: 5432, dbname: "my db", user: "user",
        password: "top@secret", sslmode: "require", connect_timeout: 3, application_name: "value_record"
      )

      built = ValueRecord::Config.new(
        url: URI::Generic.build(scheme: "postgresql", host: "db.internal", port: 5433, path: "/app_prod")
      )
      expect(built.to_pg_params).to include(host: "db.internal", port: 5433, dbname: "app_prod")
    end

    it "rejects invalid URI objects without exposing credentials" do
      [
        URI.parse("https://user:topsecret@localhost/db"),
        URI.parse("postgres:invalid"),
        URI.parse("postgresql://user:topsecret@localhost/db#frag")
      ].each do |bad_uri|
        expect { ValueRecord::Config.new(url: bad_uri) }.to raise_error(ValueRecord::ConfigurationError) do |error|
          expect(error.full_message).not_to include("topsecret")
        end
      end
    end

    it "raises ConfigurationError (not NoMethodError) for unsupported non-String/non-URI url types" do
      [123, :postgresql, Object.new, ["postgresql://localhost/db"], {host: "localhost"}, BasicObject.new].each do |bad_url|
        expect { ValueRecord::Config.new(url: bad_url) }.to raise_error(ValueRecord::ConfigurationError)
      end

      expect { ValueRecord::Config.new(url: false, dbname: "books") }.to raise_error(ValueRecord::ConfigurationError)
    end
  end
end
