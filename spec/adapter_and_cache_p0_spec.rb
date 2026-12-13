# frozen_string_literal: true

require "bigdecimal"
require "date"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Adapter, ConnectionProvider, Instrumentation, and Schema::Cache P0 hardening" do
  let(:database) { TestSupport::TestDatabase }
  let(:schema) { "vr_p0_a2_#{Process.pid}_#{rand(100_000..999_999)}" }

  before(:context) { TestSupport::TestDatabase.setup! }

  def with_isolated_connection
    database.connect do |connection|
      connection.exec("CREATE SCHEMA #{schema}")
      connection.exec("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
      yield connection
    ensure
      if connection && !connection.finished?
        connection.exec("ROLLBACK") if connection.transaction_status != PG::PQTRANS_IDLE
        connection.exec("SET client_min_messages TO warning; DROP SCHEMA IF EXISTS #{schema} CASCADE")
      end
    end
  end

  describe "nonlocal exit (throw) from BEGIN/SAVEPOINT instrumentation" do
    it "rolls back BEGIN when an instrumentation subscriber throws and leaves the connection idle and reusable" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        token = adapter.subscribe { |event| throw :stop if event.sql == "BEGIN" }

        caught = catch(:stop) do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["unreachable"])
            :unreachable
          end
          :not_thrown
        end

        adapter.unsubscribe(token)

        expect(caught).to be_nil
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(adapter).not_to be_in_transaction
        expect(adapter.open_transactions).to eq(0)

        result = adapter.transaction do
          adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["committed"])
          :ok
        end
        expect(result).to eq(:ok)
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(adapter.execute("SELECT name FROM #{schema}.items ORDER BY id").rows).to eq([["committed"]])
        adapter.close
      end
    end

    it "rolls back SAVEPOINT when an instrumentation subscriber throws inside a nested transaction" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        seen_sql = []
        token = adapter.subscribe do |event|
          seen_sql << event.sql
          throw :stop_sp if event.sql.start_with?("SAVEPOINT ")
        end

        result = adapter.transaction do
          adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["outer"])
          catch(:stop_sp) do
            adapter.transaction(requires_new: true) do
              adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["inner"])
            end
          end
          expect(adapter.open_transactions).to eq(1)
          adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["after"])
          :outer_ok
        end

        adapter.unsubscribe(token)

        expect(result).to eq(:outer_ok)
        expect(seen_sql).to include("ROLLBACK TO SAVEPOINT value_record_sp_1", "RELEASE SAVEPOINT value_record_sp_1")
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(adapter).not_to be_in_transaction
        expect(adapter.execute("SELECT name FROM #{schema}.items ORDER BY id").rows).to eq([["outer"], ["after"]])
        adapter.close
      end
    end
  end

  describe "lost transaction detection before COMMIT" do
    it "raises TransactionError instead of succeeding when a borrowed connection resets mid-transaction" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)

        expect do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["lost"])
            connection.reset
            :success
          end
        end.to raise_error(ValueRecord::TransactionError, /lost before COMMIT/i)

        expect(adapter).not_to be_in_transaction
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(adapter.execute("SELECT name FROM #{schema}.items").rows).to be_empty
        adapter.close
      end
    end

    it "raises TransactionError when a connection resets and starts a new transaction on a different backend_pid" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)

        expect do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["lost"])
            connection.reset
            connection.exec("BEGIN")
            :success
          end
        end.to raise_error(ValueRecord::TransactionError, /lost before COMMIT/i)

        connection.exec("ROLLBACK") if connection.transaction_status != PG::PQTRANS_IDLE
        expect(adapter).not_to be_in_transaction
        expect(adapter.execute("SELECT name FROM #{schema}.items").rows).to be_empty
        adapter.close
      end
    end

    it "raises TransactionError when an out-of-band ROLLBACK ends the transaction before COMMIT" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)

        expect do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["rolled-out-of-band"])
            connection.exec("ROLLBACK")
            :success
          end
        end.to raise_error(ValueRecord::TransactionError, /lost before COMMIT/i)

        expect(adapter).not_to be_in_transaction
        expect(adapter.execute("SELECT name FROM #{schema}.items").rows).to be_empty
        adapter.close
      end
    end
  end

  describe "ensure_float_precision before BEGIN without subscribers" do
    it "raises extra_float_digits to 3 even when the connection's first statement is BEGIN with no subscribers" do
      with_isolated_connection do |connection|
        connection.exec("CREATE TABLE #{schema}.floats (id BIGSERIAL PRIMARY KEY, val DOUBLE PRECISION NOT NULL)")
        connection.exec("INSERT INTO #{schema}.floats (val) VALUES (0.12345678901234567)")
        connection.exec("SET extra_float_digits = 0")

        adapter = ValueRecord::Adapter.from_connection(connection)
        value, digits = adapter.transaction do
          [
            adapter.execute("SELECT val FROM #{schema}.floats").rows.first.first,
            adapter.execute("SHOW extra_float_digits").rows.first.first.to_i
          ]
        end

        expect(digits).to eq(3)
        expect(value).to eq(0.12345678901234567)
        adapter.close
      end
    end
  end

  describe "poisoned transaction marker when ROLLBACK fails on a borrowed connection" do
    it "keeps the leaked transaction marked and rolls it back before the next transaction instead of running a SAVEPOINT" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)

        fail_once = true
        original_exec_params = connection.method(:exec_params)
        allow(connection).to receive(:exec_params) do |sql, binds = []|
          if sql == "ROLLBACK" && fail_once
            fail_once = false
            raise PG::UnableToSend, "simulated rollback failure"
          end
          original_exec_params.call(sql, binds)
        end

        expect do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["leaked"])
            raise ValueRecord::Rollback
          end
        end.to raise_error(ValueRecord::ConnectionError)

        expect(connection.transaction_status).to eq(PG::PQTRANS_INTRANS)
        expect(adapter).not_to be_in_transaction

        # Next transaction must NOT treat the failed VR transaction as a healthy external transaction.
        outcome = adapter.transaction do
          adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["fresh"])
          :ok
        end

        expect(outcome).to eq(:ok)
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(adapter.execute("SELECT name FROM #{schema}.items ORDER BY id").rows).to eq([["fresh"]])
        adapter.close
      end
    end

    it "raises TransactionError if rolling back the previously leaked transaction also fails" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)

        original_exec_params = connection.method(:exec_params)
        allow(connection).to receive(:exec_params) do |sql, binds = []|
          raise PG::UnableToSend, "rollback blocked" if sql == "ROLLBACK"

          original_exec_params.call(sql, binds)
        end
        original_exec = connection.method(:exec)
        allow(connection).to receive(:exec) do |sql, *args|
          raise PG::UnableToSend, "cleanup rollback blocked" if sql == "ROLLBACK"

          original_exec.call(sql, *args)
        end

        expect do
          adapter.transaction do
            adapter.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["leaked"])
            raise ValueRecord::Rollback
          end
        end.to raise_error(ValueRecord::ConnectionError)

        expect do
          adapter.transaction { :should_not_run }
        end.to raise_error(ValueRecord::TransactionError)

        # Restore exec so cleanup can roll back cleanly.
        allow(connection).to receive(:exec).and_call_original
        connection.exec("ROLLBACK") if connection.transaction_status != PG::PQTRANS_IDLE
        adapter.close
      end
    end
  end

  describe "strict scalar bind encoding in Adapter#encode" do
    it "accepts valid scalar bind types and rejects unsupported container/object types with TypeError" do
      with_isolated_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        model = Class.new(ValueRecord::Record)
        model.table_name = "#{schema}.items"
        model.adapter = adapter
        sample_record = model.create!(name: "sample")
        sample_projection = ValueRecord::Projection.new({id: 1})
        sample_struct = Struct.new(:x).new(1)
        sample_data = Data.define(:x).new(x: 1)

        # Valid scalar binds succeed.
        row = adapter.execute(
          "SELECT $1::integer, $2::boolean, $3::boolean, $4::integer, $5::double precision, " \
          "$6::text, $7::numeric, $8::date, $9::timestamptz, $10::numeric",
          [nil, true, false, 42, 1.5, "hello", BigDecimal("12.34"), Date.new(2025, 4, 15),
            Time.utc(2025, 4, 15, 12, 0, 0), Rational(3, 4)]
        ).rows.first
        expect(row[0..5]).to eq([nil, true, false, 42, 1.5, "hello"])
        expect(row[6]).to eq("12.34")
        expect(row[7]).to eq("2025-04-15")
        expect(row[9]).to eq("0.75")

        unsupported = [
          [1, 2],
          {a: 1},
          1..3,
          Set[1, 2],
          sample_struct,
          sample_data,
          Complex(1, 2),
          sample_record,
          sample_projection,
          Object.new
        ]
        unsupported.each do |bad|
          expect do
            adapter.execute("SELECT $1::text", [bad])
          end.to raise_error(TypeError, /cannot encode #{Regexp.escape(bad.class.to_s)} value/)
        end

        expect do
          adapter.execute("SELECT $1::text", [BasicObject.new])
        end.to raise_error(TypeError, /cannot encode/)

        # SqlExpression carrying an unserialized Array also fails at execution rather than calling Array#to_s.
        expect do
          model.where(ValueRecord::SqlExpression.new("name = ANY(?)", ["a", "b"])).to_a
        end.to raise_error(TypeError, /cannot encode Array value/)

        adapter.close
      end
    end
  end

  describe "shared connection locking across multiple Adapter.from_connection wrappers" do
    it "serializes concurrent threads and rejects child Fibers across two adapters wrapping the same PG::Connection" do
      with_isolated_connection do |connection|
        adapter_a = ValueRecord::Adapter.from_connection(connection)
        adapter_b = ValueRecord::Adapter.from_connection(connection)

        tx_started = Queue.new
        release_tx = Queue.new
        events = Queue.new

        thread_a = Thread.new do
          adapter_a.transaction do
            adapter_a.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["from_a"])
            tx_started << true

            # A child Fiber on the same thread using adapter_b must fail fast rather than interleaving.
            child = Fiber.new { adapter_b.with_connection { :never } }
            expect { child.resume }.to raise_error(ValueRecord::ConnectionError)

            # Same-fiber re-entry via adapter_b is allowed and nests safely via savepoint.
            adapter_b.transaction do
              adapter_b.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["from_b_same_fiber"])
            end

            release_tx.pop
            events << :a_committing
          end
          events << :a_done
        end

        expect(tx_started.pop(timeout: 5)).to be(true)

        thread_b_waiting = Queue.new
        thread_b = Thread.new do
          thread_b_waiting << true
          adapter_b.transaction do
            events << :b_entered
            adapter_b.execute("INSERT INTO #{schema}.items (name) VALUES ($1)", ["from_b_thread"])
          end
        end

        expect(thread_b_waiting.pop(timeout: 5)).to be(true)
        sleep 0.05
        expect(thread_b).to be_alive
        expect(events).to be_empty

        release_tx << true
        thread_a.value
        thread_b.value

        order = []
        order << events.pop until events.empty?
        expect(order.index(:a_committing)).to be < order.index(:b_entered)

        # Closing adapter_a must not close adapter_b.
        adapter_a.close
        expect(adapter_a).to be_closed
        expect(adapter_b).not_to be_closed
        expect(adapter_b.execute("SELECT name FROM #{schema}.items ORDER BY id").rows).to eq([
          ["from_a"],
          ["from_b_same_fiber"],
          ["from_b_thread"]
        ])
        adapter_b.close
      end
    end
  end

  describe "Schema::Cache transaction isolation against uncommitted DDL" do
    it "does not publish uncommitted DDL metadata from a rolled-back savepoint or transaction to global cache or other threads" do
      with_isolated_connection do |_connection|
        adapter = ValueRecord::Adapter.from_config(
          database.send(:connection_options).merge(pool_size: 2, checkout_timeout: 5)
        )
        cache = adapter.default_schema_cache
        table = "#{schema}.items"
        ephemeral = "#{schema}.tx_only_items"

        # Case 1: Cold cache miss inside a rolled-back savepoint (ALTER TABLE + CREATE TABLE).
        other_thread_saw_cached = nil
        other_thread_ephemeral_error = nil
        inside_savepoint_columns = nil
        savepoint_ready = Queue.new
        release_savepoint = Queue.new

        other_thread = Thread.new do
          expect(savepoint_ready.pop(timeout: 5)).to be(true)
          other_thread_saw_cached = cache.cached?(table)
          other_thread_ephemeral_error = begin
            cache.fetch(ephemeral)
            nil
          rescue ValueRecord::Schema::TableNotFoundError => error
            error
          end
        ensure
          release_savepoint << true
        end

        adapter.transaction do
          adapter.transaction(requires_new: true) do
            adapter.execute("ALTER TABLE #{table} ADD COLUMN uncommitted_col TEXT")
            adapter.execute("CREATE TABLE #{ephemeral} (id INTEGER PRIMARY KEY)")

            first_in_sp = cache.fetch(table)
            inside_savepoint_columns = first_in_sp.column_names
            expect(cache.cached?(table)).to be(true)
            expect(cache.size).to eq(0)
            # Repeated fetch inside the savepoint must hit the tx-local cache with zero extra SQL.
            expect(adapter.count_queries(include_schema: true) { expect(cache.fetch(table)).to equal(first_in_sp) }).to eq(0)

            ephemeral_meta = cache.fetch(ephemeral)
            expect(ephemeral_meta.column_names).to eq([:id])
            expect(adapter.count_queries(include_schema: true) { expect(cache.fetch(ephemeral)).to equal(ephemeral_meta) }).to eq(0)

            savepoint_ready << true
            expect(release_savepoint.pop(timeout: 5)).to be(true)
            raise ValueRecord::Rollback
          end

          # After savepoint rollback, outer tx must NOT see uncommitted_col or tx_only_items.
          expect(cache.fetch(table).column_names).to eq([:id, :name])
          expect { cache.fetch(ephemeral) }.to raise_error(ValueRecord::Schema::TableNotFoundError)
        end

        other_thread.value
        expect(inside_savepoint_columns).to eq([:id, :name, :uncommitted_col])
        expect(other_thread_saw_cached).to be(false)
        expect(other_thread_ephemeral_error).to be_a(ValueRecord::Schema::TableNotFoundError)
        expect(cache.size).to eq(0)
        expect(cache.fetch(table).column_names).to eq([:id, :name])

        # Case 2: Released savepoint promotes tx-local metadata to outer tx, then outer rollback discards it.
        adapter.transaction do
          adapter.transaction(requires_new: true) do
            adapter.execute("ALTER TABLE #{table} ADD COLUMN released_sp_col INTEGER")
            expect(cache.reload(table).column_names).to eq([:id, :name, :released_sp_col])
          end
          expect(adapter.count_queries(include_schema: true) do
            expect(cache.fetch(table).column_names).to eq([:id, :name, :released_sp_col])
          end).to eq(0)
          raise ValueRecord::Rollback
        end

        expect(cache.fetch(table).column_names).to eq([:id, :name])
        # Warm reads outside a transaction still issue zero SQL queries.
        expect(adapter.count_queries(include_schema: true) { cache.fetch(table) }).to eq(0)

        # Warm reads inside a transaction without DDL also hit global cache in zero SQL queries.
        adapter.transaction do
          expect(adapter.count_queries(include_schema: true) { cache.fetch(table) }).to eq(0)
        end

        adapter.close
      end
    end
  end
end
