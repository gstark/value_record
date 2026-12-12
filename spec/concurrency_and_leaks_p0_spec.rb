# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "weakref"

RSpec.describe "Concurrency deadlocks, aborted transactions, and adapter/statement leaks (P0 #12-#16)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "avoids AB-BA deadlock between a borrowed connection holder and cold Schema::Cache#fetch" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      cache = ValueRecord::Schema::Cache.for_adapter(adapter)

      holder_ready = Queue.new
      waiter_started = Queue.new

      # Wrap inspect_table to guarantee Thread B registers @in_flight before Thread A calls fetch.
      introspector = cache.instance_variable_get(:@introspector)
      original_inspect = introspector.method(:inspect_table)
      signaled = false
      introspector.define_singleton_method(:inspect_table) do |*args, **kwargs|
        unless signaled
          signaled = true
          waiter_started << true
        end
        original_inspect.call(*args, **kwargs)
      end

      holder_result = nil
      waiter_result = nil

      holder = Thread.new do
        adapter.transaction do
          holder_ready << true
          waiter_started.pop
          sleep 0.02 # let Thread B block on ConnectionProvider#acquire
          holder_result = cache.fetch("users")
        end
      end

      waiter = Thread.new do
        holder_ready.pop
        waiter_result = cache.fetch("users")
      end

      expect(holder.join(3)).not_to be_nil, "Holder deadlocked on Schema::Cache#fetch"
      expect(waiter.join(3)).not_to be_nil, "Waiter deadlocked on borrowed connection"
      expect(holder_result.name).to eq("users")
      expect(waiter_result.name).to eq("users")
    end
  end

  it "wakes all queued waiters when a borrowed ConnectionProvider disconnects" do
    TestSupport::TestDatabase.connect do |connection|
      provider = ValueRecord::ConnectionProvider.from_connection(connection)
      holder_in = Queue.new
      release_holder = Queue.new

      holder = Thread.new do
        provider.with_connection do |conn|
          holder_in << true
          release_holder.pop
          conn.close
        end
      end

      holder_in.pop

      waiter_errors = Queue.new
      waiters = Array.new(3) do
        Thread.new do
          provider.with_connection { |_conn| :unexpected }
        rescue ValueRecord::ConnectionClosedError => error
          waiter_errors << error
        end
      end

      sleep 0.05
      release_holder << true

      expect(holder.join(3)).not_to be_nil
      waiters.each do |thread|
        expect(thread.join(3)).not_to be_nil, "Queued waiter deadlocked after disconnect"
      end
      expect(waiter_errors.size).to eq(3)
    end
  end

  it "raises TransactionError instead of silently succeeding when an outer transaction was aborted" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute("CREATE TEMP TABLE aborted_tx_test (id int PRIMARY KEY)")

      expect do
        adapter.transaction do
          adapter.execute("INSERT INTO aborted_tx_test (id) VALUES (1)")
          begin
            adapter.execute("SELECT * FROM definitely_missing_table_xyz")
          rescue ValueRecord::StatementError
            # Swallowing the SQL error leaves PostgreSQL in PQTRANS_INERROR.
          end
          :pretend_committed
        end
      end.to raise_error(ValueRecord::TransactionError, /aborted/)

      expect(adapter.execute("SELECT COUNT(*) FROM aborted_tx_test").rows).to eq([[0]])
      expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
    end
  end

  it "allows closed Adapter instances cached by Persistence::SchemaCacheStore to be garbage collected" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)

      weak_refs = []
      20.times do
        adapter = ValueRecord::Adapter.from_connection(connection)
        model = Class.new(ValueRecord::Record) do
          self.table_name = "users"
        end
        model.adapter = adapter
        model.schema_cache # initializes Persistence::SchemaCacheStore cache
        weak_refs << WeakRef.new(adapter)
        adapter.close
      end

      3.times { GC.start(full_mark: true, immediate_sweep: true) }
      alive = weak_refs.count(&:weakref_alive?)
      expect(alive).to be < 5
    end
  end

  it "keeps pg_prepared_statements bounded within prepared_statement_limit inside long transactions" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection, prepared_statement_limit: 5)

      in_tx_count = nil
      adapter.transaction do
        25.times do |i|
          expect(adapter.execute("SELECT $1::int AS col_#{i}", [i], preparable: true).rows).to eq([[i]])
        end
        in_tx_count = connection.exec("SELECT COUNT(*) FROM pg_prepared_statements").getvalue(0, 0).to_i
      end
      post_tx_count = connection.exec("SELECT COUNT(*) FROM pg_prepared_statements").getvalue(0, 0).to_i

      expect(in_tx_count).to be <= 5
      expect(post_tx_count).to be <= 5

      adapter.close
    end
  end
end
