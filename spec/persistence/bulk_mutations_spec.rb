# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation, "bulk mutation isolation" do
  it "loads both methods and handles none without pg, Rails or an adapter", :isolation do
    script = <<~'RUBY'
      model = Class.new(ValueRecord::Record)
      model.table_name = :users
      abort "Unexpected update count" unless model.none.update_all(bio: "Archived") == 0
      abort "Unexpected delete count" unless model.none.delete_all == 0

      forbidden = %w[pg rails active_record activerecord active_model activemodel active_support activesupport sequel]
      gems = Gem.loaded_specs.keys & forbidden
      features = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden).source})(?:/|\.rb|\.so|-)})
      abort "Unexpected dependencies: #{gems + features}" unless gems.empty? && features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "reports a missing adapter for writes instead of running a read-only executor" do
    users = Class.new(ValueRecord::Record)
    users.table_name = :users
    [nil, ->(_) { raise "Unexpected read" }].each do |executor|
      scope = ValueRecord::Relation.new(users, executor:).where(id: 42)
      expect { scope.update_all(bio: "New") }.to raise_error(ValueRecord::ConfigurationError, /adapter/)
      expect { scope.delete_all }.to raise_error(ValueRecord::ConfigurationError, /adapter/)
    end
  end
end

RSpec.describe ValueRecord::Relation, "bulk mutations" do
  before(:context) { TestSupport::TestDatabase.setup! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  def model(table)
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = table
      klass.adapter = @adapter
    end
  end

  let(:users) { model(:users) }
  let(:posts) { model(:posts) }

  def capture(&block)
    @adapter.capture_queries(include_schema: true, include_transactions: true, &block)
  end

  it "requires an explicit true keyword for unfiltered writes before loading schema" do
    queries = capture do
      [users, users.all, users.where({})].each do |scope|
        expect { scope.update_all(active: false) }.to raise_error(ArgumentError, /allow_unfiltered: true/)
        expect { scope.update_all({allow_unfiltered: true}) }.to raise_error(ArgumentError, /allow_unfiltered: true/)
        expect { scope.update_all(active: false, allow_unfiltered: "true") }.to raise_error(ArgumentError, /allow_unfiltered: true/)
      end
      [posts, posts.all].each do |scope|
        expect { scope.delete_all }.to raise_error(ArgumentError, /allow_unfiltered: true/)
        expect { scope.delete_all(allow_unfiltered: 1) }.to raise_error(ArgumentError, /allow_unfiltered: true/)
      end
    end
    expect(queries.events).to be_empty
  end

  it "deletes only matching rows with one DELETE and returns the count without mapping rows" do
    drafts = posts.where(published: false)
    expect(ValueRecord::RowMapper).not_to receive(:new)
    expect(posts).not_to receive(:new)
    expect(ValueRecord::Projection).not_to receive(:new)

    queries = capture { drafts.delete_all }
    expect(queries.result).to eql(2)
    expect(queries.events).to contain_exactly(have_attributes(
      category: :delete, affected_rows: 2, bind_count: 1,
      sql: 'DELETE FROM "posts" WHERE "posts"."published" = $1'
    ))
    expect(@adapter.execute("SELECT id FROM posts ORDER BY id").rows).to eq([[1], [3]])
  end

  it "binds assignments before predicates and updates only matching rows without mapping them" do
    scope = users.where(company_id: 1, active: true)
    original = @adapter.execute("SELECT * FROM users WHERE id > 43 ORDER BY id").rows
    expect(ValueRecord::RowMapper).not_to receive(:new)
    expect(users).not_to receive(:new)
    expect(ValueRecord::Projection).not_to receive(:new)

    bio = "Archived ' $1"
    queries = capture { scope.update_all(bio:, active: false) }
    expect(queries.result).to eql(2)
    expect(queries.events).to contain_exactly(have_attributes(
      category: :update, affected_rows: 2, bind_count: 4,
      sql: 'UPDATE "users" SET "bio" = $1, "active" = $2 WHERE "users"."company_id" = $3 AND "users"."active" = $4'
    ))
    expect(@adapter.execute("SELECT bio, active FROM users WHERE id <= 43 ORDER BY id").rows)
      .to eq([[bio, false], [bio, false]])
    expect(@adapter.execute("SELECT * FROM users WHERE id > 43 ORDER BY id").rows).to eq(original)
  end

  it "rejects unsupported clauses even on none or with explicit permission to write every row" do
    stub_const("User", users)
    posts.belongs_to :user
    grouped = Class.new(ValueRecord::Relation) do
      def group_values = [:user_id]
    end
    having = Class.new(ValueRecord::Relation) do
      def having_clause = where_clause
    end
    scopes = {
      joins: posts.joins(:user),
      limit: posts.none.limit(0),
      offset: posts.offset(0),
      order: posts.order(:title),
      distinct: posts.distinct,
      select: posts.select(:id),
      group: grouped.new(posts),
      having: having.new(posts).where(published: true)
    }
    posts.schema_cache.clear!
    queries = capture do
      scopes.each do |clause, scope|
        expect { scope.update_all(title: "New", allow_unfiltered: true) }.to raise_error(ArgumentError, /#{clause}/)
        expect { scope.delete_all(allow_unfiltered: true) }.to raise_error(ArgumentError, /#{clause}/)
      end
    end
    expect(queries.events).to be_empty
  end

  it "rejects malformed assignments before loading schema" do
    scope = users.none
    queries = capture do
      expect { scope.update_all }.to raise_error(ArgumentError, /assignment/)
      expect { scope.update_all({}) }.to raise_error(ArgumentError, /assignment/)
      [nil, [], "active = false"].each do |input|
        expect { scope.update_all(input) }.to raise_error(ArgumentError, /Hash/)
      end
      expect { scope.update_all({bio: "A"}, active: false) }.to raise_error(ArgumentError, /both/)
      expect { scope.update_all({:bio => "A", "bio" => "B"}) }.to raise_error(ArgumentError, /Duplicate.*bio/)
      expect { scope.update_all({"" => "A"}) }.to raise_error(ArgumentError, /empty/)
      expect { scope.update_all({1 => "A"}) }.to raise_error(ArgumentError, /column name/)
    end
    expect(queries.events).to be_empty
  end

  it "returns zero for none with no SQL, even with a cold cache or explicit opt-in" do
    queries = capture do
      expect(users.none.update_all(bio: "Archived")).to eql(0)
      expect(users.none.delete_all).to eql(0)
      expect(users.none.update_all(bio: "Archived", allow_unfiltered: true)).to eql(0)
      expect(users.none.delete_all(allow_unfiltered: true)).to eql(0)
    end
    expect(queries.events).to be_empty
  end

  it "validates columns and casts against the current cached schema, including on none" do
    @adapter.transaction do
      relation = users.where(id: 42)
      @adapter.execute(<<~SQL)
        ALTER TABLE users
          DROP COLUMN bio,
          ADD COLUMN size integer GENERATED ALWAYS AS (length(first_name)) STORED,
          ADD COLUMN number bigint GENERATED ALWAYS AS IDENTITY
      SQL
      users.schema_cache.reload(:users)
      queries = capture do
        [relation, relation.none].each do |scope|
          expect { scope.update_all(bio: "A") }.to raise_error(ArgumentError, /Unknown column.*bio/)
          expect { scope.update_all({allow_unfiltered: true}) }.to raise_error(ArgumentError, /Unknown column.*allow_unfiltered/)
          expect { scope.update_all(size: 12) }.to raise_error(ArgumentError, /generated.*size/)
          expect { scope.update_all(number: 4) }.to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*number/)
          expect { scope.update_all(company_id: "invalid") }.to raise_error(ValueRecord::Types::CastError) do |error|
            expect(error.field).to eq(:company_id)
          end
        end
      end
      expect(queries.events).to be_empty
      raise ValueRecord::Rollback
    end
  end

  it "preserves timestamps and versions and rejects edits to the configured locking column" do
    users.optimistic_locking
    scope = users.where(id: 43)
    original = users.find(43)
    expect(scope.update_all({"bio" => "New"})).to eql(1)
    expect(users.find(43).to_h).to eq(original.to_h.merge(bio: "New"))

    rejected = capture do
      expect { scope.update_all("lock_version" => 5) }.to raise_error(ArgumentError, /locking column.*lock_version/)
      users.optimistic_locking(:company_id)
      expect { users.none.update_all(company_id: 2) }.to raise_error(ArgumentError, /locking column.*company_id/)
    end
    expect(rejected.events).to be_empty
  end

  it "removes driver details from constraint errors and rolls back earlier writes in the transaction" do
    original = users.order(:id).to_a.map(&:to_h)
    secret = "private@example.com"
    queries = capture do
      expect do
        @adapter.transaction do
          users.where(id: 46).update_all(bio: "Temporary")
          users.where(company_id: 1).update_all(email: secret)
        end
      end.to raise_error(ValueRecord::UniqueViolation) do |error|
        expect(error).to have_attributes(sqlstate: "23505", constraint_name: "users_email_key", cause: nil)
        expect(error.full_message).not_to include(secret)
      end
    end
    expect(queries.events.map(&:category)).to eq([:transaction, :update, :update, :transaction])
    expect(queries.events.last.sql).to eq("ROLLBACK")
    expect(users.order(:id).to_a.map(&:to_h)).to eq(original)
  end

  it "propagates a sanitized foreign key violation without callbacks, cascades or partial deletes" do
    original_users = users.order(:id).to_a.map(&:to_h)
    original_posts = posts.order(:id).to_a.map(&:to_h)
    scope = users.where(email: ["jo@example.com", "sam@example.com"])
    expect(users).not_to receive(:delete!)
    queries = capture do
      expect { scope.delete_all }.to raise_error(ValueRecord::ForeignKeyViolation) do |error|
        expect(error).to have_attributes(sqlstate: "23503", cause: nil)
        expect(error.full_message).not_to match(/example\.com|id\)=\(42\)/)
      end
    end
    expect(queries.events).to contain_exactly(have_attributes(category: :delete, bind_count: 2))
    expect(users.order(:id).to_a.map(&:to_h)).to eq(original_users)
    expect(posts.order(:id).to_a.map(&:to_h)).to eq(original_posts)
  end

  it "executes each filtered write once and returns zero when no rows match" do
    missing = users.where(id: 99)
    queries = capture do
      expect(missing.update_all(bio: nil)).to eql(0)
      expect(missing.delete_all).to eql(0)
    end
    expect(queries.events).to match([
      have_attributes(category: :update, affected_rows: 0),
      have_attributes(category: :delete, affected_rows: 0)
    ])
  end

  it "allows unfiltered model and relation writes only with the keyword option" do
    users.table_metadata
    queries = capture do
      expect(users.update_all(active: false, allow_unfiltered: true)).to eql(5)
      expect(users.all.update_all({"bio" => nil}, allow_unfiltered: true)).to eql(5)
      expect(posts.delete_all(allow_unfiltered: true)).to eql(4)
      expect(posts.all.delete_all(allow_unfiltered: true)).to eql(0)
    end
    expect(queries.events.map(&:sql)).to eq([
      'UPDATE "users" SET "active" = $1',
      'UPDATE "users" SET "bio" = $1',
      'DELETE FROM "posts"',
      'DELETE FROM "posts"'
    ])
    expect(users.all.to_a.map { |user| [user.active, user.bio] }).to eq([[false, nil]] * 5)
    expect(posts.all).to be_empty
  end

  it "treats allow_unfiltered inside a positional Hash only as an explicit column name" do
    @adapter.transaction do
      @adapter.execute("ALTER TABLE users ADD COLUMN allow_unfiltered boolean DEFAULT false")
      expect { users.update_all({allow_unfiltered: true}) }.to raise_error(ArgumentError, /allow_unfiltered: true/)
      expect(users.where(id: 42).update_all({allow_unfiltered: true})).to eql(1)
      expect(users.where(allow_unfiltered: true).to_a.map(&:id)).to eq([42])
      raise ValueRecord::Rollback
    end
  end

  it "preserves grouped OR, negation, ranges, IN, NULL checks, bound expressions and subqueries" do
    authors = posts.where(published: true).select(:user_id)
    scope = users.where(id: authors).where.not(first_name: "Sam")
      .or(users.where(id: 44..46, bio: nil))
      .where(ValueRecord::SqlExpression.new("users.id > ?", 42))
    queries = capture { scope.update_all(bio: "Selected") }
    expect(queries.result).to eql(2)
    expect(queries.events).to contain_exactly(have_attributes(category: :update, bind_count: 6))
    expect(users.where(bio: "Selected").order(:id).to_a.map(&:id)).to eq([43, 46])

    filtered = posts.where(user_id: [42, 43]).where.not(body: nil)
    deleted = capture { filtered.delete_all }
    expect(deleted.result).to eql(2)
    expect(deleted.events).to contain_exactly(have_attributes(category: :delete, bind_count: 2))
    expect(posts.order(:id).to_a.map(&:id)).to eq([2, 4])
  end

  it "casts and serializes each assignment with the relation's type registry" do
    codec = Class.new(ValueRecord::Types::TextCodec) do
      def cast(value, field: nil)
        "#{field}=#{super}"
      end

      def serialize(value)
        value.upcase
      end
    end.new(:text)
    users.type_registry = users.type_registry.register(codec:, oid: 25)
    expect(users.where(id: 42).update_all(bio: "text", first_name: "name", company_id: "02")).to eql(1)
    expect(@adapter.execute("SELECT bio, first_name, company_id FROM users WHERE id = 42").rows)
      .to eq([["BIO=TEXT", "FIRST_NAME=NAME", 2]])
  end

  it "fails closed if a nonempty clause has no predicate to compile" do
    clause = ValueRecord::Relation::WhereClause.new([""])
    state = ValueRecord::Relation::QueryState.empty.with(where_clause: clause)
    scope = ValueRecord::Relation.new(posts, state:)
    queries = capture do
      expect { scope.update_all(title: "Changed") }.to raise_error(ArgumentError, /allow_unfiltered: true/)
      expect { scope.delete_all }.to raise_error(ArgumentError, /allow_unfiltered: true/)
    end
    expect(queries.events).to be_empty
  end
end
