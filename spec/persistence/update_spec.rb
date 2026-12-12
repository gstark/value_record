# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/persistence"

RSpec.describe ValueRecord::Persistence, "update isolation" do
  it "loads update! without pg, Rails, ActiveRecord, ActiveSupport or Sequel", :isolation do
    script = <<~'RUBY'
      model = Class.new { extend ValueRecord::Persistence }
      begin
        model.update!(nil)
        abort "Accepted a non-record"
      rescue TypeError
      end
      forbidden = %w[pg rails activerecord activemodel activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end

RSpec.describe ValueRecord::Persistence, ".update!" do
  around do |example|
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      TestSupport::Fixtures.seed!(connection)
      connection.exec("BEGIN")
      example.run
    ensure
      connection.exec("ROLLBACK")
    end
  end

  let(:adapter) { ValueRecord::Adapter.from_connection(@connection) }
  let(:user) { User.find(42) }

  before do
    stub_const("User", Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence
    end)
    User.adapter = adapter
  end

  def capture(&block)
    adapter.capture_queries(include_schema: true, include_transactions: true, &block)
  end

  it "writes only the edited field in one statement and returns a new clean snapshot" do
    renamed = user.with(first_name: "Samuel")
    queries = capture { User.update!(renamed) }

    expect(queries.events).to contain_exactly(have_attributes(
      category: :update, bind_count: 2,
      sql: 'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *'
    ))
    saved = queries.result
    expect(saved).to be_instance_of(User).and be_frozen.and be_persisted
    expect(saved).not_to equal(renamed)
    expect(saved.to_h).to eq(user.to_h.merge(first_name: "Samuel")).and be_frozen
    expect(saved.first_name).to be_frozen
    expect(saved.updated_at).to be_a(Time).and be_frozen
    expect(saved.changes).to eq({})
    expect(saved).not_to be_changed
    expect(saved.with(first_name: "Sam").changes).to eq(first_name: ["Samuel", "Sam"])
    expect(user.first_name).to eq("Sam")
    expect(user.changes).to eq({})
    expect(renamed.first_name).to eq("Samuel")
    expect(renamed.changes).to eq(first_name: ["Sam", "Samuel"])
  end

  it "skips all SQL for clean and reverted snapshots even with a cold schema cache" do
    reverted = user.with(first_name: "Samuel").with(first_name: "Sam")
    User.schema_cache.clear!

    queries = capture do
      [user, reverted].each do |record|
        saved = User.update!(record)
        expect(saved).to eq(user).and be_persisted.and be_frozen
        expect(saved.changes).to eq({})
        expect(saved).not_to be_changed
      end
    end
    expect(queries.events).to be_empty
  end

  it "rejects projections, other models, subclasses and non-records before any SQL" do
    result = adapter.execute("SELECT first_name FROM users WHERE id = 42")
    projection = ValueRecord::RowMapper.new(mode: :projection).map(result).first
    expect(projection).to be_instance_of(ValueRecord::Projection)
    sibling = Class.new(ValueRecord::Record) { fields :id }.new
    subclass = Class.new(User) { fields :id }.new
    User.schema_cache.clear!

    queries = capture do
      [projection, sibling, subclass, {}, nil].each do |input|
        expect { User.update!(input) }.to raise_error(TypeError, /expected User, got/)
      end
    end
    expect(queries.events).to be_empty
  end

  it "rejects an unsaved record before checking the schema" do
    User.fields :id, :first_name
    unsaved = User.new(id: 42, first_name: "Samuel")
    queries = capture do
      expect { User.update!(unsaved) }.to raise_error(ValueRecord::RecordNotPersistedError)
    end
    expect(queries.events).to be_empty
  end

  it "reports a deleted row without exposing the key or edits" do
    renamed = user.with(first_name: "Ghost")
    @connection.exec("DELETE FROM posts WHERE user_id = 42")
    @connection.exec("DELETE FROM users WHERE id = 42")

    queries = capture do
      expect { User.update!(renamed) }.to raise_error(ValueRecord::RecordNotFound) { |error|
        expect(error).to have_attributes(model: "User", primary_key: :id, id: nil)
        expect(error.message).to include("User", ":id")
        expect(error.message).not_to match(/42|Ghost/)
      }
    end
    expect(queries.events).to contain_exactly(have_attributes(category: :update, affected_rows: 0))
    expect(user.first_name).to eq("Sam")
    expect(user.changes).to eq({})
    expect(renamed.first_name).to eq("Ghost")
    expect(renamed.changes).to eq(first_name: ["Sam", "Ghost"])
  end

  it "rejects an edit to a keyless view even after clearing the cache" do
    @connection.exec("CREATE VIEW user_names AS SELECT first_name FROM users")
    User.table_name = :user_names
    edited = User.order(:first_name).first!.with(first_name: "Samuel")
    User.schema_cache.clear!

    queries = capture do
      expect { User.update!(edited) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    end
    expect(queries.events).to be_empty
  end

  it "requires a non-null primary key in the original snapshot" do
    User.schema_cache.fetch(:users)
    missing = User.send(:from_read_row, {id: nil, first_name: "Sam"}).with(first_name: "Samuel")
    queries = capture do
      expect { User.update!(missing) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    end
    expect(queries.events).to be_empty
  end

  it "does not use a declared id as a substitute for a database primary key" do
    @connection.exec("CREATE VIEW user_details AS SELECT id, first_name FROM users")
    User.table_name = :user_details
    User.fields :id, :first_name
    edited = User.order(:id).first!.with(first_name: "Samuel")
    queries = capture do
      expect { User.update!(edited) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    end
    expect(queries.events).to be_empty
  end

  it "casts untyped edits against the target column before execution" do
    User.fields(*User.table_metadata.column_names)
    edited = user.with(company_id: "not-an-integer")
    queries = capture do
      expect { User.update!(edited) }.to raise_error(ValueRecord::Types::CastError) { |error|
        expect(error.field).to eq(:company_id)
      }
    end
    expect(queries.events).to be_empty
  end

  it "preserves a concurrent edit to a reverted field and reads the generated name" do
    @connection.exec(<<~SQL)
      ALTER TABLE users ADD COLUMN full_name text
        GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED
    SQL
    partial = user.with(first_name: "Samuel", bio: "New").with(bio: "Editor")
    @connection.exec("UPDATE users SET bio = 'Concurrent' WHERE id = 42")

    queries = capture { User.update!(partial) }
    expect(queries.events).to contain_exactly(have_attributes(
      sql: 'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *'
    ))
    expect(queries.result).to have_attributes(first_name: "Samuel", bio: "Concurrent", full_name: "Samuel Rivera")
    expect(queries.result.full_name).to be_frozen
    expect(queries.result.changes).to eq({})
    expect(partial).to have_attributes(bio: "Editor", full_name: "Sam Rivera")
  end

  it "rejects generated and identity assignments before execution" do
    @connection.exec(<<~SQL)
      ALTER TABLE users
        ADD COLUMN full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED,
        ADD COLUMN number bigint GENERATED ALWAYS AS IDENTITY
    SQL
    forged = user.with(full_name: "Samuel Rivera")
    renumbered = user.with(number: 999)
    queries = capture do
      expect { User.update!(forged) }.to raise_error(ArgumentError, /generated.*full_name/)
      expect { User.update!(renumbered) }.to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*number/)
    end
    expect(queries.events).to be_empty
  end

  it "rejects edits to a column removed from the table" do
    edited = user.with(bio: "New")
    @connection.exec("ALTER TABLE users DROP COLUMN bio")
    User.schema_cache.reload(:users)
    queries = capture do
      expect { User.update!(edited) }.to raise_error(ArgumentError, /Unknown column :bio/)
    end
    expect(queries.events).to be_empty
  end

  it "requires an adapter and a table name before execution" do
    edited = user.with(first_name: "Samuel")
    unnamed = Class.new(ValueRecord::Record) { extend ValueRecord::Persistence }
    unnamed.adapter = adapter
    unnamed_record = unnamed.send(:from_read_row, user.to_h).with(first_name: "Samuel")
    User.adapter = nil

    queries = capture do
      expect { User.update!(edited) }.to raise_error(ValueRecord::ConfigurationError, /adapter/)
      expect { unnamed.update!(unnamed_record) }.to raise_error(ValueRecord::ConfigurationError, /table_name/)
    end
    expect(queries.events).to be_empty
  end

  it "keeps associations on the input and out of the update and returned snapshot" do
    User.extend(ValueRecord::Associations::Declarations)
    User.belongs_to :company
    stub_const("Company", Class.new(ValueRecord::Record) { extend ValueRecord::Querying })
    Company.adapter = adapter
    Company.table_name = :companies
    company = Company.find(1)
    loaded = User.send(:with_loaded_associations, user, company:)
    edited = loaded.with(first_name: "Samuel")

    queries = capture { User.update!(edited) }
    expect(queries.events).to contain_exactly(have_attributes(
      sql: 'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *'
    ))
    expect(edited.loaded_associations).to eq(company:)
    expect(queries.result.loaded_associations).to be_empty
    expect(User.update!(loaded).loaded_associations).to be_empty
  end

  [
    [ValueRecord::UniqueViolation, "23505", {email: "alex@example.com"}],
    [ValueRecord::NotNullViolation, "23502", {first_name: nil, last_name: "PrivateSurname"}],
    [ValueRecord::ForeignKeyViolation, "23503", {company_id: 999_999}],
    [ValueRecord::CheckViolation, "23514", {bio: "PrivateBiography"}]
  ].each do |violation, state, edits|
    it "propagates #{violation} without exposing values or changing either snapshot" do
      @connection.exec("ALTER TABLE users ADD CHECK (length(bio) < 16)")
      original = user.to_h
      edited = user.with(**edits)
      @connection.exec("SAVEPOINT before_update")

      expect { User.update!(edited) }.to raise_error(violation) { |error|
        expect(error.sqlstate).to eq(state)
        edits.values.compact.each do |value|
          expect(error.full_message).not_to include(value.to_s)
        end
      }
      expect(user.to_h).to eq(original)
      expect(user.changes).to eq({})
      expect(edited.to_h).to eq(original.merge(edits))
      expect(edited.changes).to eq(edits.to_h { |key, value| [key, [original.fetch(key), value]] })

      @connection.exec("ROLLBACK TO SAVEPOINT before_update")
      expect(User.update!(user.with(first_name: "Samuel")).first_name).to eq("Samuel")
    end
  end

  it "binds multiple fields and matches a non-id identity key without assigning it" do
    @connection.exec(<<~SQL)
      CREATE TABLE people (
        number bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
        name text NOT NULL,
        bio text
      )
    SQL
    User.table_name = :people
    person = User.create!(name: "Sam", bio: "Editor")

    queries = capture { User.update!(person.with(name: "O'Reilly", bio: nil)) }
    expect(queries.events).to contain_exactly(have_attributes(
      bind_count: 3,
      sql: 'UPDATE "people" SET "name" = $1, "bio" = $2 WHERE "people"."number" = $3 RETURNING *'
    ))
    expect(queries.result.to_h).to eq(number: person.number, name: "O'Reilly", bio: nil)
  end
end
