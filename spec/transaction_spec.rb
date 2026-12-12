# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Adapter, "#transaction" do
  let(:database) { TestSupport::TestDatabase }
  let(:config) { {dbname: "value_record_test", pool_size: 1} }
  let(:adapter) { described_class.from_config(config, connector: ->(_) { database.connect }) }
  let(:observer) { described_class.from_config(config, connector: ->(_) { database.connect }) }

  before(:context) { TestSupport::TestDatabase.setup! }

  after do
    adapter.close
    observer.close
    database.reset!
  end

  def insert(slug)
    adapter.execute("INSERT INTO companies (name, slug) VALUES ($1, $1)", [slug])
  end

  def slugs(source = observer)
    source.execute("SELECT slug FROM companies ORDER BY id").map(&:first)
  end

  it "keeps writes on one connection and makes them visible to another only after commit" do
    result = adapter.transaction do
      expect(adapter).to be_in_transaction
      expect(adapter.open_transactions).to eq(1)
      insert("first")
      expect(slugs(adapter)).to eq(["first"])
      expect(slugs).to be_empty
      :committed
    end

    expect(adapter).not_to be_in_transaction
    expect(result).to eq(:committed)
    expect(slugs).to eq(["first"])
  end

  it "rolls back all writes and returns nil on Rollback" do
    result = adapter.transaction do
      insert("first")
      raise ValueRecord::Rollback
    end

    expect(result).to be_nil
    expect(slugs).to be_empty
  end

  it "rolls back earlier writes and propagates the original Ruby exception" do
    failure = RuntimeError.new("stop")
    expect {
      adapter.transaction do
        insert("first")
        raise failure
      end
    }.to raise_error(failure)

    expect(slugs(adapter)).to be_empty
    expect(slugs).to be_empty
  end

  it "rolls back a statement error and immediately reuses the same connection" do
    connection = adapter.with_connection(&:itself)
    expect {
      adapter.transaction do
        insert("duplicate")
        insert("duplicate")
      end
    }.to raise_error(ValueRecord::UniqueViolation)

    expect(slugs).to be_empty
    expect(adapter.with_connection(&:itself)).to equal(connection)
    expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
    adapter.transaction { insert("next") }
    expect(slugs).to eq(["next"])
  end

  it "rolls back exceptions outside StandardError" do
    failure = Interrupt.new("stop")
    expect {
      adapter.transaction do
        insert("first")
        raise failure
      end
    }.to raise_error(failure)

    expect(slugs(adapter)).to be_empty
  end

  it "tracks depth per adapter and thread and clears it after an exception" do
    expect(adapter).not_to be_in_transaction
    expect {
      adapter.transaction do
        expect(observer).not_to be_in_transaction
        expect(Thread.new { adapter.open_transactions }.value).to eq(0)
        raise "stop"
      end
    }.to raise_error(RuntimeError, "stop")
    expect(adapter.open_transactions).to eq(0)
    expect(adapter).not_to be_in_transaction
  end

  it "joins by default and commits both writes without a savepoint" do
    connection = adapter.with_connection(&:itself)
    allow(connection).to receive(:exec_params).and_call_original
    expect(connection).not_to receive(:exec_params).with(/SAVEPOINT/, [])
    adapter.transaction do
      insert("outer")
      value = adapter.transaction do
        expect(adapter.open_transactions).to eq(2)
        insert("inner")
        :joined
      end
      expect(value).to eq(:joined)
      expect(adapter.open_transactions).to eq(1)
      expect(slugs).to be_empty
    end

    expect(slugs).to eq(%w[outer inner])
  end

  it "makes the enclosing transaction roll back when a joined block raises Rollback" do
    inner = :unreached
    result = adapter.transaction do
      insert("outer")
      inner = adapter.transaction do
        insert("inner")
        raise ValueRecord::Rollback
      end
      insert("later")
      :done
    end

    expect(inner).to be_nil
    expect(result).to be_nil
    expect(slugs).to be_empty
  end

  it "propagates a joined exception and rolls back even if the parent rescues it" do
    adapter.transaction do
      insert("outer")
      expect {
        adapter.transaction do
          insert("inner")
          raise "stop"
        end
      }.to raise_error(RuntimeError, "stop")
      insert("later")
    end
    expect(slugs).to be_empty
  end

  it "rolls back only the savepoint on an explicit inner Rollback" do
    adapter.transaction do
      insert("outer")
      result = adapter.transaction(requires_new: true) do
        expect(adapter.open_transactions).to eq(2)
        insert("inner")
        raise ValueRecord::Rollback
      end
      expect(result).to be_nil
      expect(adapter.open_transactions).to eq(1)
      insert("later")
    end

    expect(slugs).to eq(%w[outer later])
  end

  it "recovers from a statement error at a savepoint so the parent can commit" do
    adapter.transaction do
      insert("outer")
      expect {
        adapter.transaction(requires_new: true) do
          insert("inner")
          insert("outer")
        end
      }.to raise_error(ValueRecord::UniqueViolation)
      insert("later")
    end

    expect(slugs).to eq(%w[outer later])
  end

  it "rolls back released savepoints with the outer transaction" do
    adapter.transaction do
      insert("outer")
      value = adapter.transaction(requires_new: true) do
        insert("inner")
        :released
      end
      expect(value).to eq(:released)
      expect(slugs(adapter)).to eq(%w[outer inner])
      expect(slugs).to be_empty
      raise ValueRecord::Rollback
    end

    expect(slugs).to be_empty
  end

  it "numbers savepoints across siblings and limits a joined rollback to its savepoint" do
    connection = adapter.with_connection(&:itself)
    allow(connection).to receive(:exec_params).and_call_original
    adapter.transaction do
      adapter.transaction(requires_new: true) do
        insert("first")
        adapter.transaction { raise ValueRecord::Rollback }
      end
      adapter.transaction(requires_new: true) { insert("second") }
    end

    expect(slugs).to eq(["second"])
    expect(connection).to have_received(:exec_params).with("SAVEPOINT value_record_sp_1", []).ordered
    expect(connection).to have_received(:exec_params).with("ROLLBACK TO SAVEPOINT value_record_sp_1", []).ordered
    expect(connection).to have_received(:exec_params).with("RELEASE SAVEPOINT value_record_sp_1", []).ordered
    expect(connection).to have_received(:exec_params).with("SAVEPOINT value_record_sp_2", []).ordered
    expect(connection).to have_received(:exec_params).with("RELEASE SAVEPOINT value_record_sp_2", []).ordered
  end

  it "requires a block" do
    expect { adapter.transaction }.to raise_error(ArgumentError, "A block is required")
  end

  it "uses the requested isolation level for an outer transaction" do
    %i[read_committed repeatable_read serializable].each do |level|
      adapter.transaction(isolation: level) do
        expect(adapter.execute("SHOW transaction_isolation").rows).to eq([[level.to_s.tr("_", " ")]])
      end
    end
  end

  it "rejects unsupported isolation levels without including the supplied value" do
    expect { adapter.transaction(isolation: "secret") {} }.to raise_error(ValueRecord::TransactionError) do |error|
      expect(error.message).not_to include("secret")
    end
    expect(adapter).not_to be_in_transaction
  end

  it "rejects isolation for both kinds of nested transactions" do
    adapter.transaction do
      [true, false].each do |requires_new|
        expect {
          adapter.transaction(requires_new:, isolation: :serializable) {}
        }.to raise_error(ValueRecord::TransactionError)
      end
      expect(adapter.open_transactions).to eq(1)
    end
  end

  context "when the driver fails" do
    let(:connection) do
      instance_double(PG::Connection, finished?: false, status: PG::CONNECTION_OK,
        transaction_status: PG::PQTRANS_IDLE, close: nil)
    end
    let(:result) { instance_double(PG::Result, nfields: 0, ntuples: 0, cmd_tuples: 0, clear: nil) }
    let(:adapter) do
      connections = [connection]
      described_class.from_config(config, connector: ->(_) { connections.shift || database.connect })
    end

    before do
      allow(connection).to receive(:exec_params).with("BEGIN", []) do
        allow(connection).to receive(:transaction_status).and_return(PG::PQTRANS_INERROR)
        result
      end
      allow(connection).to receive(:exec_params).with("ROLLBACK", []).and_raise(PG::Error, "secret")
    end

    it "discards a non-idle connection when rollback fails and opens a fresh one" do
      expect { adapter.transaction { raise ValueRecord::Rollback } }.to raise_error(ValueRecord::StatementError)
      expect(connection).to have_received(:close).once
      expect(adapter.with_connection(&:itself)).not_to equal(connection)
      expect(adapter.execute("SELECT 1").rows).to eq([[1]])
    end

    it "preserves the original exception when rollback also fails" do
      failure = RuntimeError.new("stop")
      expect { adapter.transaction { raise failure } }.to raise_error(failure)
      expect(connection).to have_received(:close).once
      expect(adapter).not_to be_in_transaction
    end

    it "reports a failed rollback without closing a borrowed connection" do
      borrowed = described_class.from_connection(connection)
      expect { borrowed.transaction { raise ValueRecord::Rollback } }.to raise_error(ValueRecord::StatementError) do |error|
        expect(error.message).not_to include("secret")
      end
      borrowed.close
      expect(connection).not_to have_received(:close)
    end

    it "translates commit errors and discards a connection that is still in a transaction" do
      allow(connection).to receive(:exec_params).with("COMMIT", []).and_raise(PG::Error, "secret")
      expect { adapter.transaction { :done } }.to raise_error(ValueRecord::StatementError) do |error|
        expect(error.message).not_to include("secret")
      end
      expect(adapter).not_to be_in_transaction
      expect(connection).to have_received(:close).once
    end
  end

  it "rolls back a nonlocal exit and leaves a borrowed connection idle" do
    database.connect do |connection|
      borrowed = described_class.from_connection(connection)
      catch(:stop) do
        borrowed.transaction do
          borrowed.execute("INSERT INTO companies (name, slug) VALUES ('First', 'first')")
          throw :stop
        end
      end
      expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
      expect(borrowed).not_to be_in_transaction
      expect(slugs).to be_empty
    end
  end

  it "propagates an unhandled joined exception through the outer transaction" do
    expect {
      adapter.transaction do
        insert("outer")
        adapter.transaction { raise "inner failure" }
      end
    }.to raise_error(RuntimeError, "inner failure")

    expect(slugs).to be_empty
    expect(adapter.open_transactions).to eq(0)
  end
end
