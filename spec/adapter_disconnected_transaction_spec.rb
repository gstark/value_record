# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Adapter, "transactions on a disconnected connection" do
  let(:database) { TestSupport::TestDatabase }
  let(:table) { "vr_disconnected_tx" }

  before(:context) do
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |conn|
      conn.exec("CREATE TABLE IF NOT EXISTS vr_disconnected_tx (id integer PRIMARY KEY)")
    end
  end

  before do
    database.with_connection { |conn| conn.exec("TRUNCATE vr_disconnected_tx") }
  end

  after(:context) do
    TestSupport::TestDatabase.with_connection do |conn|
      conn.exec("DROP TABLE IF EXISTS vr_disconnected_tx")
    end
  end

  def pooled_adapter(**options)
    described_class.from_config({dbname: "value_record_test", pool_size: 1, checkout_timeout: 1},
      connector: ->(_) { database.connect }, **options)
  end

  def persisted_ids
    database.with_connection do |conn|
      conn.exec("SELECT id FROM #{table} ORDER BY id").column_values(0).map(&:to_i)
    end
  end

  def expect_healthy(adapter)
    expect(adapter.transaction { adapter.execute("SELECT 1 AS one").rows }).to eq([[1]])
    expect(adapter.in_transaction?).to be(false)
  end

  describe "pooled adapter" do
    after { @adapter&.close }

    [false, true].each do |subscribed|
      context(subscribed ? "with an instrumentation subscriber" : "without subscribers") do
        before do
          @adapter = pooled_adapter
          @adapter.subscribe { |_event| } if subscribed
        end

        it "raises ConnectionClosedError instead of committing after finish" do
          adapter = @adapter
          expect {
            adapter.transaction do
              adapter.execute("INSERT INTO #{table} (id) VALUES (1)")
              adapter.with_connection(&:finish)
              :success
            end
          }.to raise_error(ValueRecord::ConnectionClosedError)

          expect(persisted_ids).to be_empty
          expect_healthy(adapter)
        end

        it "raises ConnectionClosedError instead of committing after close" do
          adapter = @adapter
          expect {
            adapter.transaction do
              adapter.with_connection(&:close)
              :success
            end
          }.to raise_error(ValueRecord::ConnectionClosedError)

          expect_healthy(adapter)
        end

        it "raises ConnectionClosedError instead of releasing a savepoint" do
          adapter = @adapter
          expect {
            adapter.transaction do
              adapter.transaction(requires_new: true) do
                adapter.with_connection(&:finish)
                :success
              end
            end
          }.to raise_error(ValueRecord::ConnectionClosedError)

          expect_healthy(adapter)
        end

        it "preserves the original error when rollback runs on a closed connection" do
          adapter = @adapter
          custom_error = Class.new(StandardError)
          expect {
            adapter.transaction do
              adapter.with_connection(&:finish)
              raise custom_error, "boom"
            end
          }.to raise_error(custom_error, "boom")

          expect_healthy(adapter)
        end
      end
    end

    it "raises ConnectionError when the backend is terminated before COMMIT" do
      adapter = @adapter = pooled_adapter
      expect {
        adapter.transaction do
          adapter.execute("INSERT INTO #{table} (id) VALUES (1)")
          pid = adapter.with_connection(&:backend_pid)
          database.with_connection do |killer|
            killer.exec_params("SELECT pg_terminate_backend($1)", [pid])
            # pg_terminate_backend only signals; wait for the backend to exit.
            50.times do
              break if killer.exec_params("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [pid]).ntuples.zero?
              sleep 0.05
            end
          end
          :success
        end
      }.to raise_error(ValueRecord::ConnectionError)

      expect(persisted_ids).to be_empty
      expect_healthy(adapter)
    end
  end

  describe "borrowed adapter" do
    it "raises ConnectionClosedError instead of committing after close" do
      connection = database.connect
      adapter = described_class.from_connection(connection)
      expect {
        adapter.transaction do
          adapter.execute("INSERT INTO #{table} (id) VALUES (1)")
          connection.close
          :success
        end
      }.to raise_error(ValueRecord::ConnectionClosedError)

      expect(persisted_ids).to be_empty
      expect(adapter.in_transaction?).to be(false)
    ensure
      connection.close if connection && !connection.finished?
    end
  end
end
