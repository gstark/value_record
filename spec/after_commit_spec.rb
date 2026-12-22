# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Adapter after_commit" do
  let(:adapter) do
    ValueRecord::Adapter.from_config({dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test"), pool_size: 1, checkout_timeout: 1},
      connector: ->(_) { TestSupport::TestDatabase.connect })
  end
  let(:events) { [] }
  before(:context) { TestSupport::TestDatabase.ensure_database! }
  after { adapter.close }

  it "requires a block, runs immediately outside transactions and returns nil" do
    expect { adapter.after_commit }.to raise_error(ArgumentError)
    expect(adapter.after_commit { events << :now }).to be_nil
    expect(events).to eq([:now])
  end

  it "runs in registration order after state cleanup and pool checkin without changing the return" do
    result = adapter.transaction do
      adapter.after_commit do
        expect(adapter).not_to be_in_transaction
        worker = Thread.new { adapter.execute("SELECT 1").rows }
        expect(worker.join(3)).to equal(worker)
        expect(worker.value).to eq([[1]])
        events << :first
        adapter.transaction { adapter.after_commit { events << :new_transaction } }
      ensure
        worker&.kill if worker&.alive?
      end
      adapter.transaction { adapter.after_commit { events << :joined } }
      expect(events).to be_empty
      :result
    end
    expect(result).to eq(:result)
    expect(events).to eq([:first, :new_transaction, :joined])
  end

  it "keeps released savepoint blocks and discards rolled back savepoint blocks" do
    adapter.transaction do
      adapter.after_commit { events << :outer }
      adapter.transaction(requires_new: true) do
        adapter.after_commit { events << :released }
      end
      adapter.transaction(requires_new: true) do
        adapter.after_commit { events << :discarded }
        adapter.transaction(requires_new: true) { adapter.after_commit { events << :also_discarded } }
        raise ValueRecord::Rollback
      end
      adapter.after_commit { events << :last }
    end
    expect(events).to eq([:outer, :released, :last])
  end

  it "discards blocks after outer rollback, a joined rollback and an exception" do
    adapter.transaction do
      adapter.after_commit { events << :rollback }
      raise ValueRecord::Rollback
    end
    adapter.transaction do
      adapter.after_commit { events << :outer }
      adapter.transaction do
        adapter.after_commit { events << :joined }
        raise ValueRecord::Rollback
      end
    end
    expect {
      adapter.transaction do
        adapter.after_commit { events << :exception }
        raise "failed"
      end
    }.to raise_error(RuntimeError, "failed")
    expect(events).to be_empty
  end

  it "discards blocks on nonlocal exit" do
    catch(:stop) do
      adapter.transaction do
        adapter.after_commit { events << :discarded }
        throw :stop
      end
    end
    expect(events).to be_empty
    expect(adapter).not_to be_in_transaction
  end

  it "runs every block and raises the first error after the database commits" do
    first = RuntimeError.new("first")
    adapter.execute("CREATE TABLE hook_samples (id integer)")
    expect {
      adapter.transaction do
        adapter.execute("INSERT INTO hook_samples VALUES (1)")
        adapter.after_commit do
          events << :first
          raise first
        end
        adapter.after_commit do
          events << :second
          raise "second"
        end
        adapter.after_commit { events << :last }
      end
    }.to raise_error(first)
    expect(events).to eq([:first, :second, :last])
    expect(adapter.execute("SELECT id FROM hook_samples").rows).to eq([[1]])
  ensure
    adapter.execute("DROP TABLE IF EXISTS hook_samples")
  end

  it "discards blocks when COMMIT fails a deferred constraint" do
    adapter.execute("CREATE TABLE hook_samples (id integer UNIQUE DEFERRABLE INITIALLY DEFERRED)")
    expect {
      adapter.transaction do
        adapter.after_commit { events << :discarded }
        adapter.execute("INSERT INTO hook_samples VALUES (1), (1)")
      end
    }.to raise_error(ValueRecord::UniqueViolation)
    expect(events).to be_empty
    expect(adapter).not_to be_in_transaction
  ensure
    adapter.execute("DROP TABLE IF EXISTS hook_samples")
  end

  it "discards blocks if its connection or transaction is lost" do
    expect {
      adapter.transaction do
        adapter.after_commit { events << :disconnected }
        adapter.with_connection(&:close)
      end
    }.to raise_error(ValueRecord::ConnectionClosedError)
    expect {
      adapter.transaction do
        adapter.after_commit { events << :lost }
        adapter.execute("ROLLBACK")
      end
    }.to raise_error(ValueRecord::TransactionError)
    expect(events).to be_empty
  end

  it "runs borrowed-transaction blocks at its outermost savepoint release" do
    connection = TestSupport::TestDatabase.connect
    borrowed = ValueRecord::Adapter.from_connection(connection)
    connection.exec("BEGIN")
    borrowed.transaction do
      borrowed.after_commit { events << [borrowed.in_transaction?, connection.transaction_status] }
      expect(events).to be_empty
    end
    expect(events).to eq([[false, PG::PQTRANS_INTRANS]])
  ensure
    borrowed&.close
    connection&.exec("ROLLBACK")
    connection&.close
  end

  it "isolates registration by adapter and fiber" do
    adapter.transaction do
      adapter.after_commit { events << :outer }
      Fiber.new { adapter.after_commit { events << :fiber } }.resume
      other = ValueRecord::Adapter.from_config({dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")})
      other.after_commit { events << :other }
      expect(events).to eq([:fiber, :other])
    ensure
      other&.close
    end
    expect(events).to eq([:fiber, :other, :outer])
  end
end
