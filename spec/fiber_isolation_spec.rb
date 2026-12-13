# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Per-Fiber connection and transaction isolation" do
  before(:context) { TestSupport::TestDatabase.setup! }

  let(:schema) { "vr_fiber_#{Process.pid}_#{rand(100_000..999_999)}" }
  let(:table) { "#{schema}.items" }

  def pooled_adapter(pool_size:, checkout_timeout: 5)
    ValueRecord::Adapter.from_config(
      TestSupport::TestDatabase.send(:connection_options).merge(pool_size:, checkout_timeout:)
    )
  end

  def create_table(adapter)
    adapter.execute("CREATE SCHEMA #{schema}")
    adapter.execute("CREATE TABLE #{table} (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
  end

  def insert(adapter, label)
    adapter.execute("INSERT INTO #{table} (label) VALUES ($1)", [label])
  end

  def labels(adapter)
    adapter.execute("SELECT label FROM #{table} ORDER BY id").rows.flatten
  end

  def backend_pid(adapter)
    adapter.execute("SELECT pg_backend_pid()").rows.first.first
  end

  def expect_fast_connection_error
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect { yield }.to raise_error(ValueRecord::ConnectionError)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
  end

  # Built outside the caller's block so the child's closure cannot reference the parent Fiber.
  def detached_fiber
    Fiber.new { :child }
  end

  def abandon_and_collect
    yield
    5.times { GC.start }
  end

  describe "pooled adapter" do
    after do
      @adapter&.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      @adapter&.close
    end

    it "gives a child Fiber its own connection and no view of the parent transaction" do
      @adapter = adapter = pooled_adapter(pool_size: 2)
      create_table(adapter)

      observed = nil
      adapter.transaction do
        insert(adapter, "parent")
        parent_pid = backend_pid(adapter)
        child = Fiber.new do
          observed = {
            in_transaction: adapter.in_transaction?,
            open_transactions: adapter.open_transactions,
            held: adapter.connection_held?,
            pid: backend_pid(adapter),
            visible: labels(adapter)
          }
          adapter.transaction do
            insert(adapter, "child")
            raise ValueRecord::Rollback
          end
        end
        child.resume

        expect(observed[:pid]).not_to eq(parent_pid)
        expect(adapter.in_transaction?).to be(true)
        expect(adapter.open_transactions).to eq(1)
        insert(adapter, "parent_after_child")
      end

      expect(observed).to include(in_transaction: false, open_transactions: 0, held: false, visible: [])
      expect(labels(adapter)).to eq(%w[parent parent_after_child])
    end

    it "fails fast when every pooled connection is held by another Fiber on this Thread" do
      @adapter = adapter = pooled_adapter(pool_size: 1)
      create_table(adapter)

      adapter.with_connection do |connection|
        child = Fiber.new { adapter.with_connection { :never } }
        expect_fast_connection_error { child.resume }
        expect(adapter.with_connection { |inner| inner }).to equal(connection)
      end

      adapter.transaction do
        insert(adapter, "parent")
        child = Fiber.new { adapter.transaction { insert(adapter, "child") } }
        expect_fast_connection_error { child.resume }
        expect(adapter.open_transactions).to eq(1)
        insert(adapter, "parent_after_child")
      end

      expect(labels(adapter)).to eq(%w[parent parent_after_child])
    end

    it "still waits for a connection held by another Thread" do
      @adapter = adapter = pooled_adapter(pool_size: 1, checkout_timeout: 5)
      held = Queue.new
      release = Queue.new
      holder = Thread.new do
        adapter.with_connection do
          held << true
          release.pop
        end
      end
      held.pop
      waiter = Thread.new { adapter.with_connection { :got_it } }
      sleep 0.2
      expect(waiter).to be_alive
      release << true
      expect(waiter.value).to eq(:got_it)
      holder.join
    end

    it "does not let a child Fiber pin the connection of an abandoned parent Fiber" do
      @adapter = adapter = pooled_adapter(pool_size: 1, checkout_timeout: 1)
      children = []
      abandon_and_collect do
        parent = Fiber.new do
          adapter.with_connection do
            children << detached_fiber
            Fiber.yield :held
          end
        end
        expect(parent.resume).to eq(:held)
        nil
      end

      expect(children.first).to be_alive
      expect(adapter.with_connection { :reaped }).to eq(:reaped)
    end

    it "runs Enumerator#next in its own Fiber, isolated from the parent transaction" do
      @adapter = adapter = pooled_adapter(pool_size: 2)
      create_table(adapter)
      outside = Enumerator.new { |y| y << [adapter.in_transaction?, labels(adapter)] }

      adapter.transaction do
        insert(adapter, "parent")
        inside = Enumerator.new { |y| y << [adapter.in_transaction?, labels(adapter)] }
        expect(inside.next).to eq([false, []])
        expect(outside.next).to eq([false, []])
        expect(labels(adapter)).to eq(["parent"])
      end
    end

    it "keeps re-entrant with_connection and nested transactions working in one Fiber" do
      @adapter = adapter = pooled_adapter(pool_size: 1)
      create_table(adapter)

      adapter.with_connection do |outer|
        expect(adapter.with_connection { |inner| inner }).to equal(outer)
        adapter.transaction do
          insert(adapter, "outer")
          adapter.transaction(requires_new: true) do
            insert(adapter, "rolled_back")
            raise ValueRecord::Rollback
          end
          expect(adapter.with_connection { |inner| inner }).to equal(outer)
        end
      end

      expect(labels(adapter)).to eq(["outer"])
      expect(adapter.connection_held?).to be(false)
    end
  end

  describe "borrowed connection" do
    around do |example|
      TestSupport::TestDatabase.with_connection do |conn|
        @conn = conn
        @adapter = ValueRecord::Adapter.from_connection(conn)
        create_table(@adapter)
        example.run
      ensure
        conn.exec("ROLLBACK") if conn.transaction_status != PG::PQTRANS_IDLE
        conn.exec("DROP SCHEMA IF EXISTS #{schema} CASCADE")
        @adapter.close
      end
    end

    def expect_borrowed_connection_free
      expect(@adapter.connection_held?).to be(false)
      child = Fiber.new do
        @adapter.transaction { insert(@adapter, "later_fiber") }
        @adapter.connection_held?
      end
      expect(child.resume).to be(false)
      expect(@conn.transaction_status).to eq(PG::PQTRANS_IDLE)
    end

    it "fails fast for a child Fiber created inside or outside the holder" do
      adapter = @adapter
      outside = Fiber.new { adapter.with_connection { :never } }

      adapter.transaction do
        insert(adapter, "parent")
        inside = Fiber.new { adapter.transaction { insert(adapter, "child") } }
        expect_fast_connection_error { inside.resume }
        expect_fast_connection_error { outside.resume }
        expect(adapter.open_transactions).to eq(1)
        insert(adapter, "parent_after_child")
      end

      expect(labels(adapter)).to eq(%w[parent parent_after_child])
      expect_borrowed_connection_free
      expect(labels(adapter)).to eq(%w[parent parent_after_child later_fiber])
    end

    it "fails fast for a child Fiber inside with_connection and returns nil from try_with_connection" do
      adapter = @adapter
      adapter.with_connection do
        child = Fiber.new { adapter.with_connection { :never } }
        expect_fast_connection_error { child.resume }
        expect(Fiber.new { adapter.provider.try_with_connection { :never } }.resume).to be_nil
        expect(adapter.provider.try_with_connection { :reentrant }).to eq(:reentrant)
      end
      expect_borrowed_connection_free
    end

    it "fails fast for Enumerator#next instead of deadlocking" do
      adapter = @adapter
      outside = Enumerator.new { |y| y << labels(adapter) }

      adapter.transaction do
        insert(adapter, "parent")
        inside = Enumerator.new { |y| y << labels(adapter) }
        expect_fast_connection_error { inside.next }
        expect_fast_connection_error { outside.next }
      end

      expect(labels(adapter)).to eq(["parent"])
      expect_borrowed_connection_free
    end

    it "does not let a child Fiber pin the borrowed connection of an abandoned parent Fiber" do
      adapter = @adapter
      children = []
      abandon_and_collect do
        parent = Fiber.new do
          adapter.with_connection do
            children << detached_fiber
            Fiber.yield :held
          end
        end
        expect(parent.resume).to eq(:held)
        nil
      end

      expect(children.first).to be_alive
      expect_borrowed_connection_free
    end

    it "keeps re-entrant with_connection and nested transactions working in one Fiber" do
      adapter = @adapter
      adapter.with_connection do |outer|
        expect(adapter.with_connection { |inner| inner }).to equal(outer)
        adapter.transaction do
          insert(adapter, "outer")
          adapter.transaction(requires_new: true) do
            insert(adapter, "rolled_back")
            raise ValueRecord::Rollback
          end
          expect(adapter.open_transactions).to eq(1)
        end
      end

      expect(labels(adapter)).to eq(["outer"])
      expect_borrowed_connection_free
    end
  end
end
