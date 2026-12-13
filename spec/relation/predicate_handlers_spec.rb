# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "ValueRecord predicate handlers" do
  describe "PostgreSQL predicates" do
    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec("BEGIN")
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    def model(table)
      klass = Class.new(ValueRecord::Record)
      klass.extend(ValueRecord::Querying)
      klass.table_name = table
      klass.adapter = @adapter
      klass
    end

    let(:posts) { model("posts") }
    let(:users) { model("users") }

    def ids(relation)
      relation.order(:id).to_a.map(&:id)
    end

    it "matches no users for an empty list and all users for its inverse" do
      expect(users.where(id: []).to_sql).to end_with("WHERE 1=0")
      expect(users.where.not(id: []).to_sql).to end_with("WHERE 1=1")
      expect(ids(users.where(id: []))).to eq([])
      expect(ids(users.where.not(id: []))).to eq([42, 43, 44, 45, 46])
    end

    it "casts list elements and uses equality for one element or IN for several" do
      expect(users.where(id: [42]).to_sql).to end_with('"users"."id" = $1')
      expect(ids(users.where(id: [42]))).to eq([42])
      expect(ids(users.where.not(id: [42]))).to eq([43, 44, 45, 46])

      list = ["042", 44]
      relation = users.where(id: list)
      expect(list).to eq(["042", 44])
      list.clear
      expect(relation.to_sql).to end_with('"users"."id" IN ($1, $2)')
      expect(relation.compiled_query.binds).to eq(["42", "44"])
      expect(ids(relation)).to eq([42, 44])
      expect(ids(users.where.not(id: [42, 44]))).to eq([43, 45, 46])
      expect { users.where(id: [[42]]) }.to raise_error(ValueRecord::Types::CastError, /bigint.*id/)
    end

    it "tests NULL without a bind and negates the whole list when NULL is present" do
      expect(users.where(email: [nil]).to_sql).to end_with('"users"."email" IS NULL')
      expect(users.where.not(email: [nil]).to_sql).to end_with('"users"."email" IS NOT NULL')
      expect(ids(users.where(email: [nil]))).to eq([45])
      expect(ids(users.where.not(email: [nil]))).to eq([42, 43, 44, 46])

      list = [nil, 1].freeze
      expect(users.where(company_id: list).to_sql).to end_with('("users"."company_id" = $1 OR "users"."company_id" IS NULL)')
      expect(ids(users.where(company_id: list))).to eq([42, 43, 46])
      expect(ids(users.where.not(company_id: list))).to eq([44, 45])
      emails = ["sam@example.com", nil, "jo@example.com"]
      expect(users.where(email: emails).to_sql).to end_with('("users"."email" IN ($1, $2) OR "users"."email" IS NULL)')
      expect(ids(users.where(email: emails))).to eq([42, 45, 46])
      expect(ids(users.where.not(email: emails))).to eq([43, 44])
    end

    it "binds a PostgreSQL text array as one value, including an empty array" do
      @adapter.execute("ALTER TABLE users ADD COLUMN tags text[] DEFAULT '{}'")
      @adapter.execute("UPDATE users SET tags = '{a,b}' WHERE id = 42")
      relation = users.where(tags: ["a", "b"])
      expect(relation.to_sql).to end_with('"users"."tags" = $1')
      expect(relation.compiled_query.binds).to eq(["{a,b}"])
      expect(ids(relation)).to eq([42])
      expect(ids(users.where(tags: ["b", "a"]))).to eq([])
      expect(ids(users.where(tags: []))).to eq([43, 44, 45, 46])
      expect(ids(users.where.not(tags: []))).to eq([42])
    end

    it "rejects nested lists on non-JSON scalar columns even if their codec accepts arrays" do
      custom_codec = Class.new(ValueRecord::Types::Codec) do
        def convert(value) = value
        def encode(value) = value.to_s
      end.new(:custom_text).freeze
      custom_model = Class.new(ValueRecord::Record) do
        table_name :users
        attribute_types email: custom_codec
      end
      custom_model.adapter = @adapter
      expect { custom_model.where(email: [[1, 2]]) }.to raise_error(ValueRecord::Types::CastError, /custom_text.*email/)
    end

    it "uses typed bounds and negates both comparisons for an exclusive range" do
      expect(users.where(id: "042".."044").compiled_query.binds).to eq(["42", "44"])
      expect(users.where(id: 42..44).to_sql).to end_with('"users"."id" BETWEEN $1 AND $2')
      expect(ids(users.where(id: 42..44))).to eq([42, 43, 44])
      expect(ids(users.where.not(id: 42..44))).to eq([45, 46])
      expect(users.where.not(id: 42...44).to_sql).to end_with('NOT ("users"."id" >= $1 AND "users"."id" < $2)')
      expect(ids(users.where(id: 42...44))).to eq([42, 43])
      expect(ids(users.where.not(id: 42...44))).to eq([44, 45, 46])
    end

    # Expected IDs from Active Record 8.1.4.1 on the same PostgreSQL fixtures.
    [
      [..43, "<= $1", [42, 43], [44, 45, 46]],
      [...43, "< $1", [42], [43, 44, 45, 46]],
      [45.., ">= $1", [45, 46], [42, 43, 44]],
      [45..., ">= $1", [45, 46], [42, 43, 44]],
      [-Float::INFINITY..43, "<= $1", [42, 43], [44, 45, 46]],
      [45..Float::INFINITY, ">= $1", [45, 46], [42, 43, 44]],
      [-Float::INFINITY..Float::INFINITY, "1=1", [42, 43, 44, 45, 46], []],
      [42...42, "< $2", [], [42, 43, 44, 45, 46]],
      [45...43, "< $2", [], [42, 43, 44, 45, 46]]
    ].each do |range, sql, matching, excluded|
      it "matches and inverts #{range.inspect}" do
        expect(users.where(id: range).to_sql).to end_with(sql)
        expect(ids(users.where(id: range))).to eq(matching)
        expect(ids(users.where.not(id: range))).to eq(excluded)
      end
    end

    it "treats a positive infinite start or negative infinite end as a contradiction" do
      [Float::INFINITY..43, 43..-Float::INFINITY].each do |range|
        expect(users.where(id: range).to_sql).to end_with("WHERE 1=0")
        expect(ids(users.where(id: range))).to eq([])
        expect(ids(users.where.not(id: range))).to eq([42, 43, 44, 45, 46])
      end
    end

    it "preserves NULL semantics when negating an empty finite range" do
      expect(ids(users.where.not(company_id: 1...1))).to eq([42, 43, 44, 45])
      expect(ids(users.where(company_id: -Float::INFINITY..Float::INFINITY))).to eq([42, 43, 44, 45, 46])
    end

    it "serializes timestamp bounds with the column codec" do
      range = Time.utc(2025, 1, 2)..Time.utc(2025, 1, 4)
      relation = users.where(created_at: range)
      expect(relation.compiled_query.binds).to eq(["2025-01-02T00:00:00.000000Z", "2025-01-04T00:00:00.000000Z"])
      expect(ids(relation)).to eq([43, 44, 45])
      expect(ids(users.where.not(created_at: range))).to eq([42, 46])
    end

    it "executes a single application query with a primary key subquery" do
      capture = @adapter.capture_queries do
        posts.where(user_id: users.where(active: true)).order(id: :asc).to_a
      end
      expect(capture.result.map(&:id)).to eq([1, 2, 3])
      expect(capture.application_events.map(&:sql)).to eq([
        'SELECT "posts".* FROM "posts" WHERE "posts"."user_id" IN ' \
        '(SELECT "users"."id" FROM "users" WHERE "users"."active" = $1) ORDER BY "posts"."id" ASC'
      ])
    end

    it "keeps subquery order and limit without changing the original projection" do
      active = users.where(active: true)
      first = active.order(id: :asc).limit(1)
      expect(ids(posts.where(user_id: first))).to eq([1, 2])
      expect(ids(posts.where.not(user_id: first))).to eq([3, 4])
      expect(ids(posts.where.not(user_id: active))).to eq([4])
      expect(first.to_sql).to start_with('SELECT "users".*')
    end

    it "numbers binds in SQL order across outer predicates and nested subqueries" do
      active = users.where(active: true)
      relation = posts.where(published: true).where(user_id: active).where(id: 1..10)
      expect(relation.to_sql).to eq(
        'SELECT "posts".* FROM "posts" WHERE "posts"."published" = $1 AND "posts"."user_id" IN ' \
        '(SELECT "users"."id" FROM "users" WHERE "users"."active" = $2) AND "posts"."id" BETWEEN $3 AND $4'
      )
      expect(relation.compiled_query.binds).to eq(["t", "t", "1", "10"])
      expect(ids(relation)).to eq([1, 3])

      companies = model("companies").where(slug: "north-press")
      nested = posts.where(published: false, user_id: active.where(company_id: companies), id: 1..4)
      expect(nested.compiled_query.binds).to eq(["f", "t", "north-press", "1", "4"])
      expect(ids(nested)).to eq([2])
    end

    it "requires a resolved primary key for an implicit projection" do
      @adapter.execute("CREATE VIEW active_users AS SELECT id FROM users WHERE active")
      view = model("active_users")
      capture = @adapter.capture_queries do
        expect { posts.where(user_id: view.all) }.to raise_error(ArgumentError, /active_users.*primary key/)
      end
      expect(capture.application_events).to be_empty
    end

    def projected_relation(model, *columns)
      Class.new(ValueRecord::Relation) do
        define_method(:select_values) { columns }
      end.new(model)
    end

    it "accepts one explicit column on a keyless view and rejects multiple columns before execution" do
      @adapter.execute("CREATE VIEW authors AS SELECT id AS author_id, email FROM users WHERE active")
      authors = model("authors")
      expect(ids(posts.where(user_id: projected_relation(authors, :author_id)))).to eq([1, 2, 3])

      capture = @adapter.capture_queries do
        multiple = projected_relation(users, :id, :email)
        expect { posts.where.not(user_id: multiple) }.to raise_error(ArgumentError, /one column/)
      end
      expect(capture.application_events).to be_empty
    end

    it "uses the resolved custom key for a wildcard and respects a single projected attribute" do
      posts.primary_key = :user_id
      expect(ids(users.where(id: projected_relation(posts, posts.arel_table[ValueRecord::Arel.star])))).to eq([42, 43, 44])
      expect(ids(users.where(id: projected_relation(posts, posts.arel_table[:id])))).to eq([])
    end

    it "rejects invalid subquery columns before the database executes a query" do
      capture = @adapter.capture_queries do
        [:missing, "id, email", posts.arel_table[:id]].each do |column|
          expect { posts.where(user_id: projected_relation(users, column)) }.to raise_error(ArgumentError, /column/)
        end
      end
      expect(capture.application_events).to be_empty
    end
  end

  it "retains the pinned upstream source and MIT attribution for each handler" do
    %w[array range relation].each do |name|
      relative = "relation/predicate_builder/#{name}_handler.rb"
      path = File.expand_path("../../lib/value_record/#{relative}", __dir__)
      lines = File.readlines(path, chomp: true)
      expect(lines.first(5)).to eq([
        "# frozen_string_literal: true",
        "",
        "# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)",
        "# Source: activerecord/lib/active_record/#{relative}",
        "# License: MIT (see THIRD_PARTY_NOTICES.md)"
      ])
      expect(lines[5]).to match(/\A# Local changes: .+/)
    end
  end

  it "loads all three handlers without pg, Rails, Active Support or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/relation/predicate_builder"
      builder = ValueRecord::Relation::PredicateBuilder
      %i[ArrayHandler RangeHandler RelationHandler].each { |name| builder.const_get(name, false) }
      forbidden = %w[PG Rails ActiveRecord ActiveModel ActiveSupport Arel Sequel]
      leaked = forbidden.select { |name| Object.const_defined?(name, false) }
      abort "Unexpected constants: #{leaked.inspect}" unless leaked.empty?
      features = $LOADED_FEATURES.grep(%r{/(?:pg|rails|active_record|active_model|active_support|sequel)(?:/|\.rb$)})
      abort "Unexpected features: #{features.inspect}" unless features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
