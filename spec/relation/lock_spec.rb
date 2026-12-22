# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Relation row locks" do
  let(:adapter) do
    ValueRecord::Adapter.from_config({dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test"), pool_size: 2},
      connector: ->(_) { TestSupport::TestDatabase.connect })
  end
  let(:model) do
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = :lock_samples
      klass.adapter = adapter
    end
  end

  before(:context) { TestSupport::TestDatabase.ensure_database! }
  before do
    adapter.execute("CREATE TABLE lock_samples (id integer PRIMARY KEY, name text)")
    adapter.execute("INSERT INTO lock_samples VALUES (1, 'before'), (2, 'second')")
  end
  after do
    adapter.execute("DROP TABLE lock_samples")
    adapter.close
  end

  it "builds immutable lock state with equality, removal, merging and structural checks" do
    root = model.all
    locked = root.lock
    expect(locked).to be_frozen
    expect(locked.lock_value).to eq("FOR UPDATE").and be_frozen
    expect(root.lock_value).to be_nil
    expect(locked).to eq(model.lock)
    expect(locked.hash).to eq(model.lock.hash)
    expect(locked).not_to eq(root)
    expect(locked.state.to_h[:lock_value]).to eq("FOR UPDATE")
    expect(locked.state.deconstruct_keys(nil)[:lock_value]).to eq("FOR UPDATE")
    expect(locked.except(:lock)).to eq(root)
    expect(locked.unscope(:lock)).to eq(root)
    expect(locked.lock(false)).to eq(root)
    expect(locked.lock(nil)).to eq(root)
    expect(locked.merge(model.lock("FOR SHARE")).lock_value).to eq("FOR SHARE")
    expect(locked.merge(root)).to eq(locked)
    expect { locked.or(root) }.to raise_error(ArgumentError, /lock/)
    expect { locked.and(root) }.to raise_error(ArgumentError, /lock/)
  end

  it "accepts only the lock grammar without executing SQL" do
    capture = adapter.capture_queries(include_schema: true) do
      ["FOR UPDATE", "for no key update of lock_samples nowait", "FOR SHARE", "FOR KEY SHARE OF one, two SKIP LOCKED"].each do |clause|
        expect(model.lock(clause).to_sql).to match(/FOR /i)
      end
      ["FOR UPDATE; SELECT 1", "FOR UPDATE -- comment", "FOR UPDATE OF a.b", "FOR UPDATE NOWAIT SKIP LOCKED", "FOR UPDATE OF \"a\"", true.to_s, 1, ValueRecord::Arel.sql("FOR UPDATE")].each do |clause|
        expect { model.lock(clause) }.to raise_error(ArgumentError)
      end
    end
    expect(capture.count).to eq(0)
  end

  {
    to_a: ->(r) { r.to_a }, each: ->(r) { r.each.to_a }, find: ->(r) { r.find(1) },
    find_many: ->(r) { r.find([1, 2]) }, find_by: ->(r) { r.find_by(id: 1) },
    first: ->(r) { r.first }, last: ->(r) { r.last }, take: ->(r) { r.take },
    pluck: ->(r) { r.pluck(:id) }, pick: ->(r) { r.pick(:id) }, ids: ->(r) { r.ids },
    exists: ->(r) { r.exists? }, find_each: ->(r) { r.find_each(batch_size: 1).to_a },
    find_in_batches: ->(r) { r.find_in_batches(batch_size: 1).to_a }
  }.each do |name, read|
    it "applies the lock to #{name}" do
      capture = adapter.capture_queries { adapter.transaction { read.call(model.lock) } }
      selects = capture.application_events.select { |event| event.category == :select }
      expect(selects).not_to be_empty
      expect(selects.map(&:sql)).to all(include("FOR UPDATE"))
    end
  end

  it "rejects incompatible clauses, aggregates, subqueries and bulk writes before SQL" do
    capture = adapter.capture_queries(include_schema: true) do
      [-> { model.lock.distinct.to_a }, -> { model.distinct.lock.exists? },
        -> { model.lock.group(:id).to_a }, -> { model.lock.having(ValueRecord::SqlExpression.new("true")).to_a },
        -> { model.lock.count }, -> { model.lock.sum(:id) }, -> { model.lock.minimum(:id) },
        -> { model.lock.maximum(:id) }, -> { model.lock.average(:id) },
        -> { model.where(id: model.lock) }, -> { model.lock.delete_all(allow_unfiltered: true) },
        -> { model.lock.update_all({name: "after"}, allow_unfiltered: true) }].each do |operation|
        expect(&operation).to raise_error(ArgumentError, /lock/i)
      end
    end
    expect(capture.count).to eq(0)
  end

  it "locks only the root query when associations are preloaded or included" do
    adapter.execute("CREATE TABLE lock_children (id integer PRIMARY KEY, lock_sample_id integer)")
    adapter.execute("INSERT INTO lock_children VALUES (1, 1)")
    stub_const("LockChild", Class.new(ValueRecord::Record))
    LockChild.table_name = :lock_children
    LockChild.adapter = adapter
    model.has_many :children, class_name: "LockChild", foreign_key: :lock_sample_id
    %i[preload includes].each do |method|
      capture = adapter.capture_queries do
        adapter.transaction do
          rows = model.lock.public_send(method, :children).to_a
          expect(rows.first.association(:children).map(&:id)).to eq([1])
        end
      end
      selects = capture.application_events.select { |event| event.category == :select }.map(&:sql)
      expect(selects.size).to eq(2)
      expect(selects.first).to include("FOR UPDATE")
      expect(selects.last).not_to include("FOR UPDATE")
    end
  ensure
    adapter.execute("DROP TABLE IF EXISTS lock_children")
  end

  it "rejects aggregate projections with locks before SQL" do
    capture = adapter.capture_queries(include_schema: true) do
      expect { model.lock.pluck(ValueRecord::SqlExpression.new("COUNT(*)")) }.to raise_error(ArgumentError, /lock/i)
      expect { model.select(ValueRecord::SqlExpression.new("MAX(id)")).lock }.to raise_error(ArgumentError, /lock/i)
    end
    expect(capture.count).to eq(0)
  end

  it "enforces NOWAIT and SKIP LOCKED on a second connection" do
    adapter.transaction do
      model.lock.find(1)
      worker = Thread.new do
        adapter.transaction do
          expect { model.lock("FOR UPDATE NOWAIT").find(1) }.to raise_error(ValueRecord::StatementError) { |error| expect(error.sqlstate).to eq("55P03") }
          raise ValueRecord::Rollback
        end
        adapter.transaction { model.lock("FOR UPDATE SKIP LOCKED").ids }
      end
      expect(worker.join(5)).to equal(worker)
      expect(worker.value).to eq([2])
    ensure
      worker&.kill if worker&.alive?
    end
  end

  it "returns the committed row after waiting for its lock" do
    ready = Queue.new
    worker = nil
    adapter.transaction do
      model.lock.find(1)
      model.update!(1, name: "committed")
      worker = Thread.new do
        adapter.transaction do
          adapter.execute("SET LOCAL lock_timeout = '4s'")
          ready << adapter.with_connection(&:backend_pid)
          model.lock.find(1)
        end
      end
      pid = ready.pop(timeout: 5)
      expect(pid).not_to be_nil
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      loop do
        waiting = adapter.execute("SELECT wait_event_type FROM pg_stat_activity WHERE pid = $1", [pid]).rows.dig(0, 0)
        break if waiting == "Lock"
        raise "reader did not wait for lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        Thread.pass
      end
    end
    expect(worker.join(5)).to equal(worker)
    expect(worker.value.name).to eq("committed")
  ensure
    worker&.kill if worker&.alive?
  end
end
