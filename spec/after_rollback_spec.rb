# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Adapter after_rollback" do
  let(:adapter) do
    ValueRecord::Adapter.from_config({dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test"), pool_size: 1, checkout_timeout: 1},
      connector: ->(_) { TestSupport::TestDatabase.connect })
  end
  let(:events) { [] }
  before(:context) { TestSupport::TestDatabase.ensure_database! }
  after { adapter.close }

  it "requires a block, returns nil and drops the block outside a transaction" do
    expect { adapter.after_rollback }.to raise_error(ArgumentError)
    expect(adapter.after_rollback { events << :never }).to be_nil
    expect(events).to be_empty
  end

  it "discards the blocks after a commit" do
    adapter.transaction do
      expect(adapter.after_rollback { events << :outer }).to be_nil
      adapter.transaction { adapter.after_rollback { events << :joined } }
      adapter.transaction(requires_new: true) { adapter.after_rollback { events << :savepoint } }
    end
    expect(events).to be_empty
  end

  it "runs in registration order after cleanup and pool checkin, and keeps the error" do
    expect do
      adapter.transaction do
        adapter.after_rollback do
          expect(adapter).not_to be_in_transaction
          worker = Thread.new { adapter.execute("SELECT 1").rows }
          expect(worker.join(3)).to equal(worker)
          events << :first
        ensure
          worker&.kill if worker&.alive?
        end
        adapter.transaction { adapter.after_rollback { events << :joined } }
        raise "stop"
      end
    end.to raise_error(RuntimeError, "stop")
    expect(events).to eq([:first, :joined])
  end

  it "runs for Rollback, a joined Rollback, a nonlocal exit and a failed commit" do
    adapter.transaction do
      adapter.after_rollback { events << :rollback }
      raise ValueRecord::Rollback
    end
    adapter.transaction do
      adapter.after_rollback { events << :joined }
      adapter.transaction { raise ValueRecord::Rollback }
    end
    catch(:leave) do
      adapter.transaction do
        adapter.after_rollback { events << :exit }
        throw :leave
      end
    end
    expect do
      adapter.transaction do
        adapter.execute("CREATE TEMP TABLE deferred_rows (id int UNIQUE DEFERRABLE INITIALLY DEFERRED) ON COMMIT DROP")
        adapter.execute("INSERT INTO deferred_rows VALUES (1), (1)")
        adapter.after_rollback { events << :commit }
      end
    end.to raise_error(ValueRecord::UniqueViolation)
    expect(events).to eq(%i[rollback joined exit commit])
  end

  it "runs the blocks of a savepoint once, at its own rollback" do
    adapter.transaction do
      adapter.after_rollback { events << :outer }
      adapter.transaction(requires_new: true) do
        adapter.after_rollback { events << [:savepoint, adapter.in_transaction?] }
        raise ValueRecord::Rollback
      end
      events << :after_savepoint
    end
    expect(events).to eq([[:savepoint, true], :after_savepoint])
  end

  it "runs the blocks of a released savepoint when the outer transaction rolls back" do
    adapter.transaction do
      adapter.transaction(requires_new: true) { adapter.after_rollback { events << :released } }
      events << :body
      raise ValueRecord::Rollback
    end
    expect(events).to eq(%i[body released])
  end

  it "runs every block, and raises a block error only when no other error is active" do
    register = lambda do
      adapter.after_rollback { raise "block" }
      adapter.after_rollback { events << :second }
    end
    expect do
      adapter.transaction do
        register.call
        raise ArgumentError, "original"
      end
    end.to raise_error(ArgumentError, "original")
    expect do
      adapter.transaction do
        register.call
        raise ValueRecord::Rollback
      end
    end.to raise_error(RuntimeError, "block")
    expect(events).to eq(%i[second second])
  end

  it "runs after a lost connection" do
    expect do
      adapter.transaction do
        adapter.after_rollback { events << :lost }
        adapter.with_connection(&:close)
      end
    end.to raise_error(ValueRecord::Error)
    expect(events).to eq([:lost])
  end

  it "discards the blocks of a borrowed connection when its savepoint is released" do
    connection = TestSupport::TestDatabase.connect
    borrowed = ValueRecord::Adapter.from_connection(connection)
    connection.exec("BEGIN")
    borrowed.transaction { borrowed.after_rollback { events << :released } }
    borrowed.transaction do
      borrowed.after_rollback { events << :rolled_back }
      raise ValueRecord::Rollback
    end
    connection.exec("ROLLBACK")
    expect(events).to eq([:rolled_back])
  ensure
    connection&.close
  end
end
