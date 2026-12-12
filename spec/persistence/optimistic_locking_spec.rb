# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/persistence"

RSpec.describe ValueRecord::Persistence, "optimistic locking configuration" do
  it "loads optimistic locking without pg, Rails, ActiveRecord, ActiveSupport or Sequel", :isolation do
    script = <<~'RUBY'
      model = Class.new { extend ValueRecord::Persistence }
      model.optimistic_locking true
      abort "Expected version checks" unless model.optimistic_locking? && model.locking_column == :lock_version
      abort "Missing stale error" unless ValueRecord::StaleRecordError < ValueRecord::Error
      forbidden = %w[pg rails activerecord activemodel activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "inherits the selected column until a subclass overrides or disables it" do
    parent = Class.new { extend ValueRecord::Persistence }
    child = Class.new(parent)
    expect(parent.locking_column).to be_nil
    expect(parent).not_to be_optimistic_locking

    parent.optimistic_locking true
    expect(child.locking_column).to eq(:lock_version)
    expect(child).to be_optimistic_locking
    parent.locking_column "version"
    expect(child.locking_column).to eq(:version)
    child.optimistic_locking false
    expect(child.locking_column).to be_nil
    expect(child).not_to be_optimistic_locking
    expect(parent.locking_column).to eq(:version)
    child.locking_column = :revision
    expect(child.locking_column).to eq(:revision)
    child.optimistic_locking nil
    expect(child.locking_column).to be_nil
  end

  it "rejects invalid names without changing the current configuration" do
    model = Class.new { extend ValueRecord::Persistence }
    model.optimistic_locking "version"
    [123, "", :"", " ", [], "users.version"].each do |name|
      expect { model.optimistic_locking name }.to raise_error(ArgumentError)
      expect { model.locking_column = name }.to raise_error(ArgumentError)
    end
    expect(model.locking_column).to eq(:version)
  end
end

RSpec.describe ValueRecord::Persistence, "concurrent writes" do
  around do |example|
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |first|
      TestSupport::Fixtures.seed!(first)
      TestSupport::TestDatabase.with_connection do |second|
        @first = first
        @second = second
        example.run
      end
    end
  end

  def model(table, connection)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence
    end
    klass.table_name = table
    klass.adapter = ValueRecord::Adapter.from_connection(connection)
    klass
  end

  def capture(klass, &block)
    klass.adapter.capture_queries(include_schema: true, include_transactions: true, &block)
  end

  before do
    stub_const("User", model(:users, @first))
    stub_const("OtherUser", model(:users, @second))
  end

  it "preserves unrelated edits and lets the last writer win on unlocked columns" do
    first = User.find(42)
    second = OtherUser.find(42)
    User.update!(first.with(first_name: "Samuel"))
    saved = OtherUser.update!(second.with(bio: "Updated bio"))
    expect(saved).to have_attributes(first_name: "Samuel", bio: "Updated bio", lock_version: 0)
    expect(User.find(42).to_h).to eq(saved.to_h)

    first = User.find(42)
    User.update!(first.with(first_name: "Alice"))
    OtherUser.update!(saved.with(first_name: "Bob"))
    expect(User.find(42)).to have_attributes(first_name: "Bob", bio: "Updated bio", lock_version: 0)
  end

  it "matches and increments the baseline version in the partial update" do
    User.optimistic_locking true
    original = User.find(42)
    edited = original.with(first_name: "Samuel")
    queries = capture(User) { User.update!(edited) }

    expect(queries.events).to contain_exactly(have_attributes(
      category: :update, bind_count: 4,
      sql: 'UPDATE "users" SET "first_name" = $1, "lock_version" = $2 ' \
        'WHERE "users"."id" = $3 AND "users"."lock_version" = $4 RETURNING *'
    ))
    saved = queries.result
    expect(saved).to be_frozen.and be_persisted
    expect(saved.to_h).to eq(original.to_h.merge(first_name: "Samuel", lock_version: 1))
    expect(saved.changes).to be_empty
    expect(edited.lock_version).to eq(0)
    expect(edited.changes).to eq(first_name: ["Sam", "Samuel"])
    expect(User.update!(saved.with(bio: "New")).lock_version).to eq(2)
  end

  it "rejects stale edits on either column and allows a retry from a fresh snapshot" do
    User.optimistic_locking true
    OtherUser.optimistic_locking true
    first = User.find(42)
    second = OtherUser.find(42)
    original = second.to_h
    edited = second.with(bio: "Stale bio")
    User.update!(first.with(first_name: "Samuel"))

    queries = capture(OtherUser) do
      expect { OtherUser.update!(edited) }.to raise_error(ValueRecord::StaleRecordError) { |error|
        expect(error).to be_a(ValueRecord::Error)
        expect(error).to have_attributes(model: "OtherUser", primary_key: :id, locking_column: :lock_version)
        expect(error.message).to eq("Attempted to update a stale OtherUser")
      }
    end
    expect(queries.events).to match([
      have_attributes(category: :update, affected_rows: 0),
      have_attributes(category: :select, bind_count: 1, sql: 'SELECT 1 FROM "users" WHERE "users"."id" = $1 LIMIT 1')
    ])
    expect { OtherUser.update!(second.with(first_name: "Conflict")) }.to raise_error(ValueRecord::StaleRecordError)
    expect(second).to be_frozen.and be_persisted
    expect(second.to_h).to eq(original)
    expect(second.changes).to be_empty
    expect(edited).to be_frozen.and be_persisted
    expect(edited.to_h).to eq(original.merge(bio: "Stale bio"))
    expect(edited.changes).to eq(bio: ["Editor", "Stale bio"])

    fresh = OtherUser.find(42)
    expect(fresh).to have_attributes(first_name: "Samuel", bio: "Editor", lock_version: 1)
    expect(OtherUser.update!(fresh.with(bio: "Retried")).lock_version).to eq(2)
  end

  it "protects snapshot deletes from concurrent updates and returns the deleted row" do
    post = model(:posts, @first)
    other_post = model(:posts, @second)
    post.optimistic_locking true
    other_post.optimistic_locking true
    first = post.find(2)
    second = other_post.find(2)
    saved = post.update!(first.with(title: "V1"))
    expect(saved.lock_version).to eq(1)

    failed = capture(other_post) do
      expect { other_post.delete!(second) }.to raise_error(ValueRecord::StaleRecordError, /delete a stale/)
    end
    expect(failed.events).to match([
      have_attributes(category: :delete, affected_rows: 0),
      have_attributes(category: :select, sql: 'SELECT 1 FROM "posts" WHERE "posts"."id" = $1 LIMIT 1')
    ])
    expect(second).to be_frozen.and be_persisted
    expect(second.to_h).to eq(first.to_h)
    fresh = other_post.find(2)
    expect(fresh.to_h).to eq(saved.to_h)

    queries = capture(other_post) { other_post.delete!(fresh) }
    expect(queries.events).to contain_exactly(have_attributes(
      category: :delete, bind_count: 2,
      sql: 'DELETE FROM "posts" WHERE "posts"."id" = $1 AND "posts"."lock_version" = $2 RETURNING *'
    ))
    deleted = queries.result
    expect(deleted).to be_frozen.and be_new_record
    expect(deleted.to_h).to eq(fresh.to_h).and be_frozen
    expect(deleted.title).to be_frozen
    expect(fresh).to be_frozen.and be_persisted
    expect(post.find_by(id: 2)).to be_nil
  end

  it "reports a missing row for either snapshot write after a key-only delete" do
    User.optimistic_locking true
    OtherUser.optimistic_locking true
    second = OtherUser.find(45)
    User.delete!(45)

    queries = capture(OtherUser) do
      expect { OtherUser.update!(second.with(first_name: "Ghost")) }.to raise_error(ValueRecord::RecordNotFound)
      expect { OtherUser.delete!(second) }.to raise_error(ValueRecord::RecordNotFound)
    end
    check = have_attributes(category: :select, bind_count: 1, sql: 'SELECT 1 FROM "users" WHERE "users"."id" = $1 LIMIT 1')
    expect(queries.events).to match([
      have_attributes(category: :update, affected_rows: 0), check,
      have_attributes(category: :delete, affected_rows: 0), check
    ])
    expect(second).to be_frozen.and be_persisted
    expect(second.changes).to be_empty
  end

  it "deletes directly by key without checking a version or retrying missing keys" do
    post = model(:posts, @first)
    other_post = model(:posts, @second)
    post.optimistic_locking true
    other_post.optimistic_locking true
    second = other_post.find(1)
    post.schema_cache.fetch(:posts)
    queries = capture(post) { post.delete!(1) }
    expect(queries.events).to contain_exactly(have_attributes(
      category: :delete, bind_count: 1,
      sql: 'DELETE FROM "posts" WHERE "posts"."id" = $1 RETURNING *'
    ))
    expect(queries.result.to_h).to eq(second.to_h)
    expect { other_post.update!(second.with(title: "X")) }.to raise_error(ValueRecord::RecordNotFound)
    missing = capture(post) { expect { post.delete!(1) }.to raise_error(ValueRecord::RecordNotFound) }
    expect(missing.events).to contain_exactly(have_attributes(category: :delete, affected_rows: 0))
  end

  it "increments the database version in a key-only patch and invalidates older snapshots" do
    User.optimistic_locking true
    OtherUser.optimistic_locking true
    second = OtherUser.find(42)
    User.schema_cache.fetch(:users)
    queries = capture(User) { User.update!(42, bio: "Patched") }
    expect(queries.events).to contain_exactly(have_attributes(
      category: :update, bind_count: 2,
      sql: 'UPDATE "users" SET "bio" = $1, "lock_version" = "users"."lock_version" + 1 ' \
        'WHERE "users"."id" = $2 RETURNING *'
    ))
    expect(queries.result).to be_frozen.and be_persisted
    expect(queries.result.changes).to be_empty
    expect(queries.result).to have_attributes(bio: "Patched", lock_version: 1)
    expect { OtherUser.update!(second.with(first_name: "Stale")) }.to raise_error(ValueRecord::StaleRecordError)
    expect(OtherUser.find(42).to_h).to eq(queries.result.to_h)
  end

  it "skips clean snapshots and rejects manual version edits before loading the schema" do
    User.optimistic_locking
    original = User.find(42)
    edited = original.with(lock_version: 99, bio: "Forged")
    reverted = edited.with(lock_version: 0, bio: "Editor")
    User.schema_cache.clear!

    queries = capture(User) do
      expect(User.update!(original)).to eq(original)
      expect(User.update!(reverted)).to eq(original)
      expect { User.update!(edited) }.to raise_error(ArgumentError, /locking column/)
      expect { User.update!(42, lock_version: 5) }.to raise_error(ArgumentError, /locking column/)
      expect { User.update!(42, {"lock_version" => 5}) }.to raise_error(ArgumentError, /locking column/)
    end
    expect(queries.events).to be_empty
  end

  it "rejects snapshot writes with no baseline version" do
    User.optimistic_locking true
    missing = User.send(:from_read_row, {id: 42, first_name: "Sam"})
    unversioned = User.send(:from_read_row, {id: 42, first_name: "Sam", lock_version: nil})

    queries = capture(User) do
      [missing, unversioned].each do |record|
        expect { User.update!(record.with(first_name: "Edited")) }.to raise_error(ArgumentError, /version/)
        expect { User.delete!(record) }.to raise_error(ArgumentError, /version/)
      end
    end
    expect(queries.events).to be_empty
  end

  it "rejects missing, non-integer, generated, identity and primary key columns before writing" do
    @first.exec(<<~SQL)
      ALTER TABLE users
        ADD COLUMN computed integer GENERATED ALWAYS AS (lock_version + 1) STORED,
        ADD COLUMN sequence_number bigint GENERATED BY DEFAULT AS IDENTITY,
        ALTER COLUMN id DROP IDENTITY
    SQL
    user = User.find(45)
    queries = capture(User) do
      %i[missing first_name computed sequence_number id].each do |column|
        User.optimistic_locking column
        snapshot_error = (column == :missing) ? ArgumentError : ValueRecord::ConfigurationError
        expect { User.update!(user.with(bio: "New")) }.to raise_error(snapshot_error)
        expect { User.update!(45, bio: "New") }.to raise_error(ValueRecord::ConfigurationError)
        expect { User.delete!(user) }.to raise_error(snapshot_error)
        expect { User.delete!(45) }.to raise_error(ValueRecord::ConfigurationError)
      end
    end
    expect(queries.events).to be_empty
  end

  it "uses a custom version for snapshots and patches and lets a subclass opt out" do
    @first.exec("ALTER TABLE users ADD COLUMN version bigint NOT NULL DEFAULT 7")
    User.optimistic_locking :version
    child = Class.new(User)
    child.table_name = :users
    first = child.find(42)
    saved = child.update!(first.with(bio: "Edited"))
    expect(saved).to have_attributes(version: 8, lock_version: 0)
    patched = User.update!("42", "first_name" => "O'Reilly", "bio" => nil)
    expect(patched).to have_attributes(first_name: "O'Reilly", bio: nil, version: 9, lock_version: 0)
    expect { child.delete!(saved) }.to raise_error(ValueRecord::StaleRecordError) { |error|
      expect(error.locking_column).to eq(:version)
    }

    child.optimistic_locking false
    unlocked = child.update!(first.with(bio: "Unlocked"))
    expect(unlocked).to have_attributes(first_name: "O'Reilly", bio: "Unlocked", version: 9)
    expect(User.locking_column).to eq(:version)
  end

  it "checks the next version against the integer range before executing SQL" do
    @first.exec("ALTER TABLE users ADD COLUMN revision smallint NOT NULL DEFAULT 32767")
    User.locking_column :revision
    edited = User.find(42).with(bio: "Too late")
    queries = capture(User) do
      expect { User.update!(edited) }.to raise_error(ValueRecord::Types::RangeError) { |error|
        expect(error.field).to eq(:revision)
      }
    end
    expect(queries.events).to be_empty
    expect(edited.revision).to eq(32_767)
    expect(edited.changes).to eq(bio: ["Editor", "Too late"])
  end
end
