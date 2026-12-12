# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe "Relation includes and preload" do
  before do
    base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
    stub_const("Company", Class.new(base))
    stub_const("User", Class.new(base))
    stub_const("Post", Class.new(base))

    Company.has_many :users
    User.belongs_to :company
    User.has_many :posts
    Post.belongs_to :author, class_name: "User", foreign_key: :user_id
    Post.belongs_to :user
  end

  describe "immutable query state and upfront validation" do
    it "defaults to empty frozen values and returns self when given no arguments" do
      base = User.all

      expect(User.includes_values).to eq([]).and be_frozen
      expect(User.preload_values).to eq([]).and be_frozen
      expect(base.includes_values).to eq([]).and be_frozen
      expect(base.preload_values).to eq([]).and be_frozen
      expect(base.includes).to equal(base)
      expect(base.preload).to equal(base)
      expect(User.includes).to eq(base)
      expect(User.preload).to eq(base)
      expect(base.inspect).not_to include("includes=")
      expect(base.inspect).not_to include("preload=")
    end

    it "snapshots mutable association specs deeply, deduplicates chains, and formats inspect" do
      base = User.all
      company_name = +"company"
      posts_key = +"posts"
      author_val = +"author"
      nested_arg = {posts_key => author_val}
      list_arg = [company_name, nested_arg]

      included = base.includes(list_arg).includes(:company, :posts)
      preloaded = base.preload(posts_key => [author_val]).preload(:company)

      company_name.clear
      posts_key.clear
      author_val.clear
      nested_arg.clear
      list_arg.clear

      expect(base.includes_values).to be_empty.and be_frozen
      expect(base.preload_values).to be_empty.and be_frozen

      expect(included).to be_frozen
      expect(included.state).to be_frozen
      expect(included.includes_values).to eq([:company, {posts: :author}]).and be_frozen
      expect(included.includes_values.last).to be_frozen
      expect(included.preload_values).to eq([]).and be_frozen
      expect(included).to eql(User.includes(:company, posts: :author))
      expect(included.inspect).to include("includes=2")
      expect(included.inspect).not_to include("preload=")

      expect(preloaded).to be_frozen
      expect(preloaded.preload_values).to eq([{posts: :author}, :company]).and be_frozen
      expect(preloaded.preload_values.first).to be_frozen
      expect(preloaded.inspect).to include("preload=2")
      expect(preloaded.inspect).not_to include("includes=")

      both = included.preload(:company)
      expect(both.inspect).to include("includes=2").and include("preload=1")
    end

    it "validates includes_values and preload_values on QueryState" do
      base = User.all

      [nil, :company, [Object.new], [""], [{}], [[]], [{posts: []}], [{123 => :author}]].each do |invalid|
        expect { base.state.with(includes_values: invalid) }.to raise_error(ArgumentError, /includes_values/)
        expect { base.state.with(preload_values: invalid) }.to raise_error(ArgumentError, /preload_values/)
      end

      nested = {posts: :author}
      state = base.state.with(includes_values: [nested], preload_values: [:company])
      nested[:extra] = :user

      expect(state.includes_values).to eq([{posts: :author}]).and be_frozen
      expect(state.includes_values.first).to be_frozen
      expect(state.preload_values).to eq([:company]).and be_frozen
    end

    it "does not alter compiled SQL when includes or preload are added" do
      base = User.where(active: true).order(:id)
      included = base.includes(:company, posts: :author).preload(:company)

      expect(included.to_sql).to eq(base.to_sql)
      expect(included.compiled_query).to eq(base.compiled_query)
    end

    it "rejects unknown associations, duplicate hash keys, empty containers, invalid types, and raw SQL at chain time" do
      [
        nil,
        123,
        "",
        " ",
        "JOIN posts ON true",
        "posts.author",
        {},
        [],
        {posts: {}},
        {posts: []},
        {posts: nil},
        {posts: 123},
        {posts: ""},
        {123 => :author},
        [:company, {}],
        [:company, []],
        ValueRecord::Arel.sql("posts"),
        ValueRecord::SqlExpression.new("posts")
      ].each do |invalid|
        expect { User.includes(invalid) }.to raise_error(ArgumentError)
        expect { User.preload(invalid) }.to raise_error(ArgumentError)
      end

      expect { User.includes(:missing) }
        .to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)
      expect { User.preload(:missing) }
        .to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)
      expect { User.includes(posts: :missing) }
        .to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*Post/)
      expect { User.preload(posts: {author: :missing}) }
        .to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)

      expect { User.includes(:posts => :author, "posts" => :user) }
        .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*posts/)
      expect { User.preload(:posts => :author, "posts" => :user) }
        .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*posts/)

      plain = Class.new.extend(ValueRecord::Querying)
      plain.table_name = :users
      expect { plain.includes(:posts) }.to raise_error(ArgumentError, /association/)
      expect { plain.preload(:posts) }.to raise_error(ArgumentError, /association/)
    end

    it "rejects filtering on an included or preloaded table without an explicit join offline" do
      expect { User.includes(:company).where(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(:company\).*left_joins\(:company\)/i)
      expect { User.preload(:company).where(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(:company\).*left_joins\(:company\)/i)
      expect { Post.includes(user: :company).where(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(user: :company\).*left_joins\(user: :company\)/i)
      expect { User.includes(:company).where.not(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(:company\)/i)
      expect { User.includes(:company).rewhere(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(:company\)/i)
      expect { User.includes(:company).having(companies: {name: "North Press"}) }
        .to raise_error(ArgumentError, /companies.*joins\(:company\)/i)
      expect { User.where(companies: {name: "North Press"}).includes(:company) }
        .to raise_error(ArgumentError, /companies/)
    end
  end

  describe "query combinators" do
    it "supports unscope and except for includes and preload independently" do
      base = User.where(active: true).order(:id)
      relation = base.includes(:company).preload(:posts)

      expect(relation.unscope(:includes)).to eq(base.preload(:posts))
      expect(relation.unscope(:preload)).to eq(base.includes(:company))
      expect(relation.unscope(:includes, :preload)).to eq(base)
      expect(relation.except(:includes)).to eq(base.preload(:posts))
      expect(relation.except(:preload)).to eq(base.includes(:company))
      expect(relation.except(:includes, :preload)).to eq(base)
      expect(relation.includes_values).to eq([:company])
      expect(relation.preload_values).to eq([:posts])
    end

    it "merges same-model includes and preload specs cleanly and rejects foreign-scope eager loads" do
      merged = Company.includes(users: :company)
        .preload(:users)
        .merge(Company.includes(users: :posts).preload(users: :company))

      expect(merged.includes_values).to eq([{users: [:company, :posts]}])
      expect(merged.preload_values).to eq([{users: :company}])

      expect { User.joins(:posts).merge(Post.includes(:author)) }
        .to raise_error(ArgumentError, /foreign scope.*includes/i)
      expect { User.joins(:posts).merge(Post.preload(:author)) }
        .to raise_error(ArgumentError, /foreign scope.*preload/i)

      filtered = User.joins(:posts).includes(:company, :posts).merge(Post.where(published: true))
      expect(filtered.includes_values).to eq([:company, :posts])
      expect(filtered.to_sql).to include('WHERE "posts"."published" = $1')
    end

    it "requires matching includes and preload specs for #or and #and" do
      left_inc = User.includes(:company).where(id: 42)
      right_inc = User.includes("company").where(id: 43)
      expect(left_inc.or(right_inc).includes_values).to eq([:company])
      expect(left_inc.and(right_inc).includes_values).to eq([:company])

      left_pre = User.preload(:company).where(id: 42)
      right_pre = User.preload("company").where(id: 43)
      expect(left_pre.or(right_pre).preload_values).to eq([:company])
      expect(left_pre.and(right_pre).preload_values).to eq([:company])

      expect { left_inc.or(User.where(id: 43)) }.to raise_error(ArgumentError, /:includes/)
      expect { left_inc.and(User.where(id: 43)) }.to raise_error(ArgumentError, /:includes/)
      expect { left_pre.or(User.where(id: 43)) }.to raise_error(ArgumentError, /:preload/)
      expect { left_pre.and(User.where(id: 43)) }.to raise_error(ArgumentError, /:preload/)
      expect { left_inc.or(left_pre) }.to raise_error(ArgumentError, /:includes.*:preload|:preload.*:includes/)
    end
  end

  describe "PostgreSQL execution" do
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

    before do
      Company.adapter = @adapter
      User.adapter = @adapter
      Post.adapter = @adapter
    end

    it "validates and compiles includes and preload with zero database or schema queries" do
      capture = @adapter.capture_queries(include_schema: true) do
        relation = User.includes(:company, posts: :author).preload(:company).order(:id)
        expect(relation.to_sql).to eq('SELECT "users".* FROM "users" ORDER BY "users"."id" ASC')
        expect(relation.compiled_query.binds).to eq([])

        expect { User.includes(:missing) }.to raise_error(ValueRecord::Associations::UnknownAssociationError)
        expect { User.preload(posts: :missing) }.to raise_error(ValueRecord::Associations::UnknownAssociationError)
        expect { User.includes({}) }.to raise_error(ArgumentError)
        expect { User.includes([]) }.to raise_error(ArgumentError)
      end

      expect(capture.count).to eq(0)
    end

    it "executes includes and preload in bounded batched queries with zero SQL on association reads" do
      [Company, User, Post].each(&:table_metadata)

      capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:company, posts: :author).order(:id).to_a
      end

      # 1 users query + 1 companies query + 1 posts query + 1 post authors query.
      expect(capture.count).to eq(4)
      users = capture.result
      expect(users).to be_frozen
      expect(users.map(&:id)).to eq([42, 43, 44, 45, 46])

      reads = @adapter.capture_queries(include_schema: true) do
        users.map do |user|
          expect(user).to be_frozen
          expect(user.association_loaded?(:company)).to be(true)
          expect(user.association_loaded?(:posts)).to be(true)
          posts = user.association(:posts)
          expect(posts).to be_frozen
          [
            user.id,
            user.association(:company)&.name,
            posts.map { |post| [post.id, post.association(:author).id] }
          ]
        end
      end

      expect(reads.count).to eq(0)
      expect(reads.result).to eq([
        [42, "North Press", [[1, 42], [2, 42]]],
        [43, "North Press", [[3, 43]]],
        [44, "Oak Studio", [[4, 44]]],
        [45, "Oak Studio", []],
        [46, nil, []]
      ])
    end

    it "deduplicates overlapping preload and includes specs into one query per association" do
      [Company, User, Post].each(&:table_metadata)

      capture = @adapter.capture_queries(include_schema: true) do
        User.preload(:company, :posts).includes(:company, posts: :author).order(:id).to_a
      end

      # 1 users + 1 companies + 1 posts + 1 authors (no duplicate company or posts queries).
      expect(capture.count).to eq(4)
      user42 = capture.result.first
      expect(user42.association(:company).name).to eq("North Press")
      expect(user42.association(:posts).first.association(:author).id).to eq(42)

      branch_capture = @adapter.capture_queries(include_schema: true) do
        User.preload(posts: :user).includes(posts: :author).where(id: 42).to_a
      end
      # 1 users + 1 posts (shared) + 1 posts.user + 1 posts.author.
      expect(branch_capture.count).to eq(4)
      post = branch_capture.result.first.association(:posts).first
      expect(post.association(:user).id).to eq(42)
      expect(post.association(:author).id).to eq(42)
    end

    it "preloads has_one associations via includes and raises AmbiguousHasOneError on duplicates" do
      @adapter.execute("CREATE TEMP TABLE profiles (id bigint PRIMARY KEY, user_id bigint, contact text)")
      @adapter.execute("INSERT INTO profiles VALUES (1, 42, 'sam@example.com'), (2, 44, 'lee@example.com')")
      schema = @adapter.execute("SELECT pg_my_temp_schema()::regnamespace::text").rows.first.first

      profile_class = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      profile_class.adapter = @adapter
      profile_class.table_name = "#{schema}.profiles"
      stub_const("Profile", profile_class)
      User.has_one :profile
      [User, Profile].each(&:table_metadata)

      capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:profile).order(:id).to_a
      end
      expect(capture.count).to eq(2)
      expect(capture.result.map { |u| u.association(:profile)&.contact }).to eq(
        ["sam@example.com", nil, "lee@example.com", nil, nil]
      )

      User.has_one :post
      expect { User.includes(:post).where(id: 42).to_a }
        .to raise_error(ValueRecord::Associations::AmbiguousHasOneError)
    end

    it "preloads through all finder and batch methods" do
      [Company, User, Post].each(&:table_metadata)

      first_user = User.includes(:company, :posts).first
      expect(first_user.id).to eq(42)
      expect(first_user.association(:company).name).to eq("North Press")
      expect(first_user.association(:posts).map(&:id)).to eq([1, 2])

      last_user = User.preload(:company, :posts).last
      expect(last_user.id).to eq(46)
      expect(last_user.association_loaded?(:company)).to be(true)
      expect(last_user.association(:company)).to be_nil
      expect(last_user.association(:posts)).to eq([]).and be_frozen

      found = User.includes(:company).find(43)
      expect(found.association(:company).name).to eq("North Press")

      found_many = User.includes(:company).find([44, 42])
      expect(found_many.map { |u| [u.id, u.association(:company).name] }).to eq([
        [44, "Oak Studio"],
        [42, "North Press"]
      ])

      found_by = User.preload(:posts).find_by(id: 42)
      expect(found_by.association(:posts).map(&:id)).to eq([1, 2])

      taken = User.includes(:company).order(:id).take(2)
      expect(taken.map { |u| u.association(:company).name }).to eq(["North Press", "North Press"])

      batch_capture = @adapter.capture_queries(include_schema: true) do
        batches = []
        User.includes(:company).find_in_batches(batch_size: 2) do |batch|
          batches << batch.map { |u| [u.id, u.association(:company)&.name] }
        end
        batches
      end
      # 3 batch page queries ([42,43], [44,45], [46]) + 2 company preload queries (batch 3 has only nil company_id).
      expect(batch_capture.count).to eq(5)
      expect(batch_capture.result).to eq([
        [[42, "North Press"], [43, "North Press"]],
        [[44, "Oak Studio"], [45, "Oak Studio"]],
        [[46, nil]]
      ])

      each_ids = []
      User.preload(:posts).find_each(batch_size: 2) do |user|
        expect(user.association_loaded?(:posts)).to be(true)
        each_ids << [user.id, user.association(:posts).map(&:id)]
      end
      expect(each_ids).to eq([[42, [1, 2]], [43, [3]], [44, [4]], [45, []], [46, []]])
    end

    it "runs zero preload queries when the primary query returns zero rows or relation is none" do
      [Company, User, Post].each(&:table_metadata)

      empty_capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:company, :posts).where(id: 999_999).to_a
      end
      expect(empty_capture.count).to eq(1)
      expect(empty_capture.result).to eq([]).and be_frozen

      none_capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:company, :posts).none.to_a
      end
      expect(none_capture.count).to eq(0)
      expect(none_capture.result).to eq([]).and be_frozen
    end

    it "does not run preload queries for count or exists?" do
      [Company, User, Post].each(&:table_metadata)

      count_capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:company, :posts).count
      end
      expect(count_capture.count).to eq(1)
      expect(count_capture.result).to eq(5)

      exists_capture = @adapter.capture_queries(include_schema: true) do
        User.includes(:company, :posts).exists?
      end
      expect(exists_capture.count).to eq(1)
      expect(exists_capture.result).to be(true)
    end

    describe "interaction with joins and filters" do
      it "supports joins + includes with and without distinct, preloading associations cleanly" do
        [Company, User, Post].each(&:table_metadata)

        dup_capture = @adapter.capture_queries(include_schema: true) do
          User.joins(:posts).includes(:company, :posts).order(:id).to_a
        end
        expect(dup_capture.count).to eq(3)
        expect(dup_capture.result.map(&:id)).to eq([42, 42, 43, 44])
        dup_capture.result.each do |user|
          expect(user.association_loaded?(:company)).to be(true)
          expect(user.association_loaded?(:posts)).to be(true)
        end
        expect(dup_capture.result[0].association(:posts).map(&:id)).to eq([1, 2])
        expect(dup_capture.result[1].association(:posts).map(&:id)).to eq([1, 2])

        distinct_capture = @adapter.capture_queries(include_schema: true) do
          User.joins(:posts).distinct.includes(:company, :posts).order(:id).to_a
        end
        expect(distinct_capture.count).to eq(3)
        expect(distinct_capture.result.map(&:id)).to eq([42, 43, 44])
        expect(distinct_capture.result.map { |u| [u.id, u.association(:company).name, u.association(:posts).map(&:id)] })
          .to eq([
            [42, "North Press", [1, 2]],
            [43, "North Press", [3]],
            [44, "Oak Studio", [4]]
          ])
      end

      it "filters parents via joined where while preloading each matched parent's full association" do
        [User, Post].each(&:table_metadata)

        relation = User.joins(:posts).where(posts: {published: true}).distinct.includes(:posts).order(:id)
        expect(relation.to_sql).to eq(
          'SELECT DISTINCT "users".* FROM "users" ' \
          'INNER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
          'WHERE "posts"."published" = $1 ORDER BY "users"."id" ASC'
        )

        capture = @adapter.capture_queries(include_schema: true) { relation.to_a }
        expect(capture.count).to eq(2)

        users = capture.result
        expect(users.map(&:id)).to eq([42, 43])

        reads = @adapter.capture_queries(include_schema: true) do
          users.map { |user| [user.id, user.association(:posts).map(&:id)] }
        end
        expect(reads.count).to eq(0)
        # User 42 matched via published post 1, and preloading loads user 42's full :posts collection ([1, 2]).
        expect(reads.result).to eq([[42, [1, 2]], [43, [3]]])
      end

      it "supports chaining includes before explicit joins and where on the joined table" do
        [Company, User].each(&:table_metadata)

        relation = User.includes(:company).joins(:company).where(companies: {name: "North Press"}).order(:id)
        capture = @adapter.capture_queries(include_schema: true) { relation.to_a }

        expect(capture.count).to eq(2)
        expect(capture.result.map(&:id)).to eq([42, 43])
        reads = @adapter.capture_queries(include_schema: true) do
          capture.result.map { |user| user.association(:company).name }
        end
        expect(reads.count).to eq(0)
        expect(reads.result).to eq(["North Press", "North Press"])
      end

      it "supports left_joins + where(id: nil) + includes with frozen empty preloaded collections" do
        [Company, User, Post].each(&:table_metadata)

        relation = User.left_joins(:posts).where(posts: {id: nil}).includes(:company, :posts).order(:id)
        capture = @adapter.capture_queries(include_schema: true) { relation.to_a }

        # 1 parent query + 1 companies query + 1 posts query (returns 0 rows).
        expect(capture.count).to eq(3)
        users = capture.result
        expect(users.map(&:id)).to eq([45, 46])

        reads = @adapter.capture_queries(include_schema: true) do
          users.map do |user|
            expect(user.association_loaded?(:company)).to be(true)
            expect(user.association_loaded?(:posts)).to be(true)
            posts = user.association(:posts)
            expect(posts).to eq([]).and be_frozen
            [user.id, user.association(:company)&.name, posts]
          end
        end
        expect(reads.count).to eq(0)
        expect(reads.result).to eq([[45, "Oak Studio", []], [46, nil, []]])
      end

      it "composes joins + includes with foreign-scope merge and where.missing / where.associated" do
        [Company, User, Post].each(&:table_metadata)

        merged = User.joins(:posts).includes(:company, :posts).merge(Post.where(published: true)).distinct.order(:id)
        capture = @adapter.capture_queries(include_schema: true) { merged.to_a }
        expect(capture.count).to eq(3)
        expect(capture.result.map { |u| [u.id, u.association(:company).name, u.association(:posts).map(&:id)] }).to eq([
          [42, "North Press", [1, 2]],
          [43, "North Press", [3]]
        ])

        missing = User.includes(:company, :posts).where.missing(:posts).order(:id).to_a
        expect(missing.map { |u| [u.id, u.association(:company)&.name, u.association(:posts)] }).to eq([
          [45, "Oak Studio", []],
          [46, nil, []]
        ])
      end

      it "rejects filtering on an included-but-unjoined table with zero SQL" do
        capture = @adapter.capture_queries(include_schema: true) do
          expect { User.includes(:company).where(companies: {name: "North Press"}) }
            .to raise_error(ArgumentError, /companies.*includes.*joins\(:company\).*left_joins\(:company\)/i)
          expect { User.preload(:company).where(companies: {name: "North Press"}) }
            .to raise_error(ArgumentError, /companies.*preload.*joins\(:company\).*left_joins\(:company\)/i)
          expect { User.left_joins(:posts).includes(:company, :posts).where(companies: {name: "North Press"}) }
            .to raise_error(ArgumentError, /companies.*joins\(:company\)/i)
        end
        expect(capture.count).to eq(0)

        User.table_metadata
        where_first = @adapter.capture_queries(include_schema: true) do
          expect { User.where(companies: {name: "North Press"}).includes(:company) }
            .to raise_error(ArgumentError, /companies/)
        end
        expect(where_first.count).to eq(0)
      end

      it "rejects includes and preload on partial select projections with zero application SQL" do
        [Company, User].each(&:table_metadata)

        capture = @adapter.capture_queries(include_schema: true) do
          expect { User.select(:id, :email).includes(:company).to_a }
            .to raise_error(ArgumentError, /select|projection/i)
          expect { User.includes(:company).select(:id, :email).to_a }
            .to raise_error(ArgumentError, /select|projection/i)
          expect { User.select(:id, :email).preload(:company).to_a }
            .to raise_error(ArgumentError, /select|projection/i)
          expect { User.select(id: :user_id).includes(:company).to_a }
            .to raise_error(ArgumentError, /select|projection/i)
          expect { User.select(:id, :email).includes(:company).where(id: 999_999).to_a }
            .to raise_error(ArgumentError, /select|projection/i)
        end
        expect(capture.count).to eq(0)

        # Full-record selections and reselect/unscope(:select) remain supported.
        star = User.select(User.arel_table[ValueRecord::Arel.star]).includes(:company).order(:id).first
        expect(star).to be_a(User)
        expect(star.association(:company).name).to eq("North Press")

        reselected = User.select(:id, :email).includes(:company).reselect.order(:id).first
        expect(reselected).to be_a(User)
        expect(reselected.association(:company).name).to eq("North Press")

        unscoped = User.select(:id, :email).includes(:company).unscope(:includes).order(:id).first
        expect(unscoped).to be_a(ValueRecord::Projection)
      end
    end
  end

  it "loads and chains includes and preload without pg, Rails, or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record"

      class Company < ValueRecord::Record
        has_many :users
      end

      class User < ValueRecord::Record
        belongs_to :company
        has_many :posts
      end

      class Post < ValueRecord::Record
        belongs_to :user
      end

      relation = User.joins(:posts).includes(:company, posts: :user).preload(:company)
      abort unless relation.frozen?
      abort unless relation.includes_values == [:company, {posts: :user}]
      abort unless relation.preload_values == [:company]
      abort unless relation.to_sql.include?('INNER JOIN "posts"')

      forbidden = %w[pg rails railties active_record activerecord active_model activemodel active_support activesupport sequel]
      gems = Gem.loaded_specs.keys & forbidden
      features = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden)})(?:/|\.rb\z)})
      abort "Unexpected dependencies: #{gems + features}" unless gems.empty? && features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
