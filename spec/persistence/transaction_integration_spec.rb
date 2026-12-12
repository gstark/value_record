# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Persistence, "transactions across operation types" do
  let(:database) { TestSupport::TestDatabase }
  let(:first_adapter) { pooled_adapter }
  let(:second_adapter) { pooled_adapter }

  def pooled_adapter
    ValueRecord::Adapter.from_config({dbname: "value_record_test", pool_size: 1, checkout_timeout: 1},
      connector: ->(_) { database.connect })
  end

  def model(table)
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = table
      klass.adapter = first_adapter
    end
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  before do
    second_adapter.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    expect(first_adapter.with_connection(&:backend_pid)).not_to eq(second_adapter.with_connection(&:backend_pid))
    stub_const("User", model(:users))
    stub_const("Post", model(:posts))
    User.optimistic_locking true
  end

  after do
    first_adapter.close
    second_adapter.close
    expect(Gem.loaded_specs.keys & %w[rails activerecord activesupport sequel]).to be_empty
    expect(Object.constants & %i[Rails ActiveRecord ActiveSupport Sequel]).to be_empty
  end

  def state(adapter)
    {
      users: adapter.execute("SELECT * FROM users ORDER BY id").hashes,
      posts: adapter.execute("SELECT * FROM posts ORDER BY id").hashes
    }
  end

  def expect_statements(*categories, &block)
    capture = first_adapter.capture_queries(include_schema: true, include_transactions: true, &block)
    expect(capture.events.map(&:category)).to eq(categories)
    capture.result
  end

  def create_and_update
    created = User.create!(first_name: "Ada", last_name: "Byron", email: "ada@example.com")
    updated = User.update!(created.with(last_name: "Lovelace"))
    expect(updated.lock_version).to eq(1)
    [created, updated]
  end

  def bulk_writes(user_id)
    Post.table_metadata
    changed = expect_statements(:update) { User.where(company_id: 1).update_all(active: false) }
    expect(changed).to eq(2)

    # Force multiple batches so each bulk insert and upsert joins the open transaction.
    inserted = expect_statements(:insert, :insert) do
      Post.insert_all!([{user_id:, title: "First"}, {user_id:, title: "Second"}], batch_size: 1, returning: true)
    end
    skipped = expect_statements(:insert, :insert) do
      Post.insert_all([{id: 3, user_id:, title: "Duplicate"}, {id: 10, user_id:, title: "Third"}], batch_size: 1)
    end
    expect(skipped.rows).to eq([{id: 10}])

    # The first upsert also reads the unique index catalog.
    upserted = expect_statements(:schema, :insert, :insert) do
      User.upsert_all([
        {email: "jo@example.com", first_name: "Joseph", last_name: "Kim"},
        {email: "grace@example.com", first_name: "Grace", last_name: "Hopper"}
      ], unique_by: :email, batch_size: 1)
    end
    expect(upserted.count).to eq(2)

    deleted = expect_statements(:delete) { Post.where(user_id: 42).delete_all }
    expect(deleted).to eq(2)
    expect(Post.delete!(4).title).to eq("Notes")
    inserted
  end

  it "publishes every write to the second connection only at the outer commit" do
    original = state(second_adapter)
    capture = first_adapter.capture_queries(include_transactions: true) do
      first_adapter.transaction do
        _, updated = create_and_update
        bulk_writes(updated.id)
        expect(state(second_adapter)).to eq(original)
        state(first_adapter)
      end
    end

    expect(capture.transaction_events.map(&:sql)).to eq(%w[BEGIN COMMIT])
    committed = state(second_adapter)
    expect(committed).to eq(capture.result)
    expect(committed[:users].map { |row| row.values_at("first_name", "last_name", "active", "lock_version") }).to eq([
      ["Sam", "Rivera", false, 0], ["Alex", "Lee", false, 2], ["Alex", "Lee", false, 0],
      ["Ari", "Patel", true, 1], ["Joseph", "Kim", true, 1], ["Ada", "Lovelace", true, 1],
      ["Grace", "Hopper", true, 0]
    ])
    expect(committed[:posts].map { |row| row.fetch("title") }).to eq(%w[News First Second Third])
  end

  def violate_uniqueness
    User.where(company_id: 1).update_all(email: "private@example.com")
  end

  def expect_snapshots(created, updated, inserted)
    expect([created, updated]).to all(be_frozen.and(be_persisted))
    expect(created).to have_attributes(last_name: "Byron", lock_version: 0)
    expect(updated).to have_attributes(id: created.id, last_name: "Lovelace", lock_version: 1)
    expect(inserted).to be_a(ValueRecord::BulkInsertResult).and be_frozen
    expect(inserted.count).to eq(2)
    expect(inserted.rows).to be_frozen
    expect(inserted.rows).to all(be_frozen.and(be_persisted))
    expect(inserted.rows.map(&:title)).to eq(%w[First Second])
    expect { inserted.rows.first.title << "!" }.to raise_error(FrozenError)
  end

  shared_examples "full rollback" do
    [:unique_violation, :explicit_rollback].each do |failure|
      it "restores all rows, keeps snapshots and reuses the connection after #{failure}" do
        original = state(second_adapter)
        connection = first_adapter.with_connection(&:itself)
        attempts = 0
        created = updated = inserted = nil
        run = lambda do
          first_adapter.transaction do
            attempts += 1
            created, updated = create_and_update
            inserted = bulk_writes(updated.id)
            raise ValueRecord::Rollback if failure == :explicit_rollback

            violate_uniqueness
          end
        end

        if failure == :explicit_rollback
          expect(run.call).to be_nil
        else
          expect(&run).to raise_error(ValueRecord::UniqueViolation) do |error|
            expect(error.message).to eq("PostgreSQL unique violation (SQLSTATE 23505, constraint: users_email_key)")
            expect(error.cause).to be_nil
            expect(error.full_message).not_to include("private@example.com")
          end
        end

        expect(attempts).to eq(1)
        expect(first_adapter).not_to be_in_transaction
        expect(first_adapter.open_transactions).to eq(0)
        expect(connection.transaction_status).to eq(PG::PQTRANS_IDLE)
        # A checkout on another thread cannot reuse a leaked checkout from this thread.
        checkout = Thread.new { first_adapter.with_connection(&:itself) }
        expect(checkout.join(2)).to eq(checkout)
        expect(checkout.value).to equal(connection)
        expect(state(first_adapter)).to eq(original)
        expect(state(second_adapter)).to eq(original)
        expect_snapshots(created, updated, inserted)

        saved = User.create!(first_name: "Ada", last_name: "Byron", email: "ada@example.com")
        first_adapter.transaction { User.update!(saved.with(last_name: "Lovelace")) }
        expect(state(second_adapter)[:users].last).to include("id" => saved.id, "last_name" => "Lovelace")
      end
    end
  end

  context "with a one-connection pool" do
    include_examples "full rollback"
  end

  context "with a direct connection" do
    around do |example|
      database.with_connection do |connection|
        @connection = connection
        example.run
      end
    end

    let(:first_adapter) { ValueRecord::Adapter.from_connection(@connection) }

    include_examples "full rollback"
  end

  it "undoes only savepoint writes and commits outer writes on both sides of the error" do
    original = state(second_adapter)
    outer_attempts = inner_attempts = 0
    committed = first_adapter.transaction do
      outer_attempts += 1
      _, updated = create_and_update
      before_savepoint = state(first_adapter)
      expect {
        first_adapter.transaction(requires_new: true) do
          inner_attempts += 1
          bulk_writes(updated.id)
          violate_uniqueness
        end
      }.to raise_error(ValueRecord::UniqueViolation)

      expect(state(first_adapter)).to eq(before_savepoint)
      Post.create!(user_id: updated.id, title: "After savepoint")
      expect(state(second_adapter)).to eq(original)
      state(first_adapter)
    end

    expect([outer_attempts, inner_attempts]).to eq([1, 1])
    expect(state(second_adapter)).to eq(committed)
    expect(committed[:users]).to match([*original[:users], a_hash_including("last_name" => "Lovelace", "lock_version" => 1)])
    expect(committed[:posts]).to match([*original[:posts], a_hash_including("title" => "After savepoint")])
  end
end
