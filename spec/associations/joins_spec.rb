# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe "Direct association joins" do
  before do
    base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
    stub_const("User", Class.new(base))
    stub_const("Company", Class.new(base))
    stub_const("Post", Class.new(base))
    User.belongs_to :company
    User.has_many :posts
  end

  it "compiles ordered inner and left joins offline with only the base projection" do
    relation = User.joins(:company).left_joins(:posts)
    expect(relation.to_sql).to eq(
      'SELECT "users".* FROM "users" INNER JOIN "companies" ON "companies"."id" = "users"."company_id" ' \
      'LEFT OUTER JOIN "posts" ON "posts"."user_id" = "users"."id"'
    )
    joins = ValueRecord::Relation::Executor.build_select_manager(relation).join_sources
    expect(joins.map(&:class)).to eq([ValueRecord::Arel::Nodes::InnerJoin, ValueRecord::Arel::Nodes::OuterJoin])
    expect(joins.map(&:right)).to all(be_a(ValueRecord::Arel::Nodes::On))
    expect(User.left_outer_joins(:posts)).to eq(User.left_joins(:posts))
    expect(User.all.left_outer_joins(:posts)).to eq(User.left_joins(:posts))
  end

  it "uses the reflected class, table and keys for has_one and belongs_to" do
    Post.table_name = 'blog"posts'
    User.has_one :article, class_name: "Post", foreign_key: :author_code, primary_key: :code
    User.belongs_to :employer, class_name: "Company", foreign_key: :employer_slug, primary_key: :slug
    expect(User.joins(:article, "employer").to_sql).to end_with(
      'INNER JOIN "blog""posts" ON "blog""posts"."author_code" = "users"."code" ' \
      'INNER JOIN "companies" ON "companies"."slug" = "users"."employer_slug"'
    )
  end

  it "snapshots association names and removes duplicate joins without changing the parent" do
    base = User.all
    name = +"company"
    joined = base.joins(name, :posts, :company).joins("posts")
    name.clear
    expect(base.joins_values).to be_empty.and be_frozen
    expect(User.joins_values).to be_empty.and be_frozen
    expect(base.joins).to equal(base)
    expect(base.left_joins).to equal(base)
    expect(joined).to be_frozen
    expect(joined.state).to be_frozen
    expect(joined.joins_values).to be_frozen
    expect(joined.joins_values).to all(be_frozen)
    expect(joined).to eql(User.joins(:company, :posts))
    expect(joined.to_sql.scan("INNER JOIN").size).to eq(2)
    expect(joined.inspect).to include("joins=2")
    expect(base.inspect).not_to include("joins=")
    [nil, :company, [Object.new]].each do |invalid|
      expect { base.state.with(joins_values: invalid) }.to raise_error(ArgumentError, /joins_values/)
    end
  end

  it "rejects invalid join types and mutable tables in query state" do
    state = User.joins(:company).state
    join = state.joins_values.first
    expect(join.table).to be_frozen
    expect(join.table.name).to be_frozen
    expect { state.with(joins_values: [join.with(type: :raw)]) }.to raise_error(ArgumentError)
    expect { state.with(joins_values: [join.with(table: join.table.dup)]) }.to raise_error(ArgumentError)
  end

  it "rejects malformed names, SQL and empty nested specifications at chain time" do
    [nil, "", " ", "JOIN posts ON true", {}, [], ValueRecord::Arel.sql("posts")].each do |invalid|
      expect { User.joins(invalid) }.to raise_error(ArgumentError)
    end
    expect { User.left_joins(:missing) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)
    plain = Class.new.extend(ValueRecord::Querying)
    plain.table_name = :users
    expect { plain.joins(:posts) }.to raise_error(ArgumentError, /association/)
  end

  it "rejects conflicting join types for the same association" do
    expect { User.joins(:posts).left_joins(:posts) }.to raise_error(ArgumentError, /posts/)
    expect { User.left_joins(:posts).joins(:posts) }.to raise_error(ArgumentError, /posts/)
  end

  it "qualifies offline predicates only for tables in the relation" do
    joined = User.left_joins(:posts)
    expect(joined.where(posts: {id: nil}).to_sql).to end_with('WHERE "posts"."id" IS NULL')
    expect { joined.where(companies: {id: 1}) }.to raise_error(ArgumentError, /companies/)
  end

  it "merges joins in first-seen order and rejects conflicting join types" do
    left = User.left_joins(:posts)
    right = User.joins(:company).left_joins(:posts)
    joined = left.merge(right)
    expect(joined).to eq(left.joins(:company))
    expect(joined.to_sql).to match(/LEFT OUTER JOIN "posts".*INNER JOIN "companies"/)
    expect { left.merge(User.joins(:posts)) }.to raise_error(ArgumentError, /posts/)
  end

  it "removes both join types independently of other clauses" do
    base = User.where(active: true).order(:id)
    relation = base.joins(:company).left_joins(:posts)
    expect(relation.unscope(:joins)).to eq(base)
    expect(relation.except(:joins)).to eq(base)
    expect(relation.joins_values.size).to eq(2)
  end

  it "requires the same ordered joins for #or and #and" do
    left = User.joins(:posts, :company).where(id: 42)
    right = User.joins("posts").joins(:company).where(id: 43)
    expect(left.or(right).to_sql).to include('"users"."id" = $1 OR "users"."id" = $2')
    expect(left.and(right).to_sql).to include('"users"."id" = $1 AND "users"."id" = $2')
    [User.all, User.joins(:company, :posts), User.left_joins(:posts).joins(:company)].each do |other|
      expect { left.or(other) }.to raise_error(ArgumentError, /:joins/)
      expect { left.and(other) }.to raise_error(ArgumentError, /:joins/)
    end
  end

  describe "PostgreSQL queries" do
    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @adapter = ValueRecord::Adapter.from_connection(connection)
        example.run
      end
    end

    before { User.adapter = @adapter }

    it "builds joins without schema queries and compiles joins with zero warm schema queries" do
      build_capture = @adapter.capture_queries(include_schema: true) do
        User.left_outer_joins(:company).joins(:posts).order(:id)
      end
      expect(build_capture.count).to eq(0)

      cold = @adapter.capture_queries(include_schema: true) { build_capture.result.to_sql }
      expect(cold.application_events).to be_empty
      expect(cold.schema_events.size).to eq(1)
      expect(cold.result).to match(/LEFT OUTER JOIN "companies".*INNER JOIN "posts"/)

      warm = @adapter.capture_queries(include_schema: true) { build_capture.result.to_sql }
      expect(warm.count).to eq(0)
      expect(warm.result).to eq(cold.result)
    end

    it "returns a separate base snapshot per match without loading associations" do
      relation = User.joins(:company, :posts).order(:id)
      capture = @adapter.capture_queries { relation.to_a }
      expect(capture.count).to eq(1)
      users = capture.result
      expect(users.map(&:id)).to eq([42, 42, 43, 44])
      expect(users.first).not_to equal(users[1])
      expect(users.map(&:to_h)).to eq(TestSupport::Fixtures.data[:users].values_at(0, 0, 1, 2))
      users.each do |user|
        expect(user).to be_a(User).and be_frozen
        expect(user.association_loaded?(:company)).to be(false)
        expect(user.association_loaded?(:posts)).to be(false)
      end
      expect(relation.distinct.to_a.map(&:id)).to eq([42, 43, 44])
    end

    it "retains unmatched parents and finds only those without posts" do
      relation = User.left_joins(:posts).order(:id)
      expect(relation.to_a.map(&:id)).to eq([42, 42, 43, 44, 45, 46])
      missing = relation.where(posts: {id: nil})
      expect(missing.to_sql).to include('WHERE "posts"."id" IS NULL')
      expect(missing.to_a.map(&:id)).to eq([45, 46])
    end

    it "casts interleaved predicates with the base model's cache and preserves bind order" do
      relation = User.joins(:company, :posts).where(
        active: true, companies: {name: "North Press"}, posts: {published: true, id: ["01", 2]}, users: {id: "042"}
      )
      expect(User.schema_cache.cached?("companies")).to be(true)
      expect(User.schema_cache.cached?("posts")).to be(true)
      expect(relation.to_sql).to end_with(
        'WHERE "users"."active" = $1 AND "companies"."name" = $2 AND "posts"."published" = $3 ' \
        'AND "posts"."id" IN ($4, $5) AND "users"."id" = $6'
      )
      expect(relation.compiled_query.binds).to eq(["t", "North Press", "t", "1", "2", "42"])
      expect(relation.to_a.map(&:id)).to eq([42])
    end

    it "uses the configured registry for joined columns" do
      codec = ValueRecord::Types::IntegerCodec.new(:custom_id, bits: 16)
      User.type_registry = ValueRecord::Types::Registry.new.register(codec:, oid: 20)
      expect { User.joins(:posts).where(posts: {id: 32_768}) }.to raise_error(ValueRecord::Types::RangeError)
    end

    it "negates joined predicates and replaces only the named column on that table" do
      relation = User.joins(:posts).where(id: 42, posts: {id: 1}).where.not("posts" => {"title" => "Draft"})
      expect(relation.to_a.map(&:id)).to eq([42])
      changed = relation.rewhere(posts: {id: 2})
      expect(changed.compiled_query.binds).to eq(["42", "Draft", "2"])
      expect(changed.to_a).to be_empty
      expect(changed.rewhere(posts: {title: "Draft"}).to_a.map(&:id)).to eq([42])
    end

    it "rejects unknown columns and tables outside the relation" do
      relation = User.joins(:posts)
      expect { relation.where(posts: {missing: nil}) }.to raise_error(ValueRecord::UnknownColumnError, /missing.*posts/)
      expect { relation.where.not(companies: {id: 1}) }.to raise_error(ArgumentError, /companies/)
      expect { User.where(posts: {id: 1}) }.to raise_error(ArgumentError, /posts/)
      expect(User.schema_cache.cached?("companies")).to be(false)
    end

    it "checks duplicate columns within each table in a mixed predicate" do
      relation = User.joins(:posts)
      expect { relation.where(:id => 42, :posts => {id: 1}, "id" => 43) }.to raise_error(ArgumentError, /Duplicate column.*id/)
      expect { relation.where(id: 42, users: {id: 43}) }.to raise_error(ArgumentError, /Duplicate column.*id/)
    end
  end
end
