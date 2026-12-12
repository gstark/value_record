# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe ValueRecord::Associations::Preloader do
  describe "collections and nested graph preloading" do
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
      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      base.adapter = @adapter
      stub_const("Company", Class.new(base))
      stub_const("Post", Class.new(base))
      stub_const("User", Class.new(base))

      Company.has_many :users
      User.belongs_to :company
      User.has_many :posts
      Post.belongs_to :author, class_name: "User", foreign_key: :user_id
    end

    describe "has_many collections" do
      it "preloads frozen child arrays in ascending primary-key order including empty collections" do
        [Company, User].each(&:table_metadata)
        companies = Company.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(companies, :users)
        end

        expect(capture.count).to eq(1)
        expect(capture.application_events.first.sql).to include('ORDER BY "users"."id" ASC')

        loaded = capture.result
        expect(loaded).to be_frozen
        expect(loaded.map(&:id)).to eq([1, 2, 3])

        reads = @adapter.capture_queries(include_schema: true) do
          loaded.map do |company|
            expect(company.association_loaded?(:users)).to be(true)
            children = company.association(:users)
            expect(children).to be_frozen
            expect(children).to all(be_frozen)
            children.map(&:id)
          end
        end

        expect(reads.count).to eq(0)
        expect(reads.result).to eq([[42, 43], [44, 45], []])
        expect(companies.first.association_loaded?(:users)).to be(false)
      end

      it "preloads user posts including frozen empty arrays for users without posts" do
        [User, Post].each(&:table_metadata)
        users = User.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users, :posts)
        end

        expect(capture.count).to eq(1)
        reads = @adapter.capture_queries(include_schema: true) do
          capture.result.map do |user|
            expect(user.association_loaded?(:posts)).to be(true)
            posts = user.association(:posts)
            expect(posts).to be_frozen
            posts.map(&:id)
          end
        end

        expect(reads.count).to eq(0)
        expect(reads.result).to eq([[1, 2], [3], [4], [], []])
      end

      it "orders has_many children deterministically by primary key even when inserted out of order" do
        [User, Post].each(&:table_metadata)

        @adapter.execute("BEGIN")
        begin
          @adapter.execute(<<~SQL)
            INSERT INTO posts (id, user_id, title, body, published, lock_version)
            VALUES (30, 45, 'Third', 'Body', false, 0),
                   (10, 45, 'First', 'Body', false, 0),
                   (20, 45, 'Second', 'Body', false, 0)
          SQL

          users = User.where(id: 45).to_a
          loaded = described_class.preload(users, :posts)
          expect(loaded.first.association(:posts).map(&:id)).to eq([10, 20, 30])
        ensure
          @adapter.execute("ROLLBACK")
        end
      end

      it "attaches frozen empty arrays with zero queries when all has_many owner keys are nil" do
        User.has_many :authored_posts, class_name: "Post", primary_key: :email, foreign_key: :title
        user_without_email = User.where(id: 45).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(user_without_email, {authored_posts: :author})
        end

        expect(capture.count).to eq(0)
        loaded = capture.result.first
        expect(loaded.association_loaded?(:authored_posts)).to be(true)
        expect(loaded.association(:authored_posts)).to eq([]).and be_frozen
      end

      it "preloads has_many against a keyless target table without ordering by a missing primary key" do
        @adapter.execute("CREATE TEMP TABLE tags (post_id bigint NOT NULL, label text NOT NULL)")
        @adapter.execute("INSERT INTO tags VALUES (1, 'launch'), (1, 'featured'), (3, 'edition')")
        schema = @adapter.execute("SELECT pg_my_temp_schema()::regnamespace::text").rows.first.first

        tag_class = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
        tag_class.adapter = @adapter
        tag_class.table_name = "#{schema}.tags"
        stub_const("Tag", tag_class)
        Post.has_many :tags

        posts = Post.order(:id).to_a
        capture = @adapter.capture_queries { described_class.preload(posts, :tags) }

        expect(capture.count).to eq(1)
        expect(capture.application_events.first.sql).not_to include("ORDER BY")
        expect(capture.result.map { |post| post.association(:tags).map(&:label).sort }).to eq(
          [["featured", "launch"], [], ["edition"], []]
        )
        expect(capture.result.map { |post| post.association(:tags) }).to all(be_frozen)
      end
    end

    describe "multi-level nested and sibling graphs" do
      it "loads siblings and nested associations in bounded queries, shares frozen targets, and enforces depth" do
        [Company, User, Post].each(&:table_metadata)

        capture = @adapter.capture_queries(include_schema: true) do
          users = User.order(id: :desc).to_a
          described_class.preload(users, [:company, {posts: :author}])
        end

        # 1 parent query + 3 association queries (companies, posts, post authors)
        expect(capture.count).to eq(4)
        users = capture.result
        expect(users).to be_frozen
        expect(users.map(&:id)).to eq([46, 45, 44, 43, 42])

        reads = @adapter.capture_queries(include_schema: true) do
          user42 = users.find { |user| user.id == 42 }
          expect(user42.association(:company).name).to eq("North Press")
          posts = user42.association(:posts)
          expect(posts).to be_frozen
          expect(posts.map(&:id)).to eq([1, 2])

          post1, post2 = posts
          author1 = post1.association(:author)
          author2 = post2.association(:author)
          expect(author1).to be_frozen
          expect(author1.id).to eq(42)
          expect(author1).to equal(author2)

          # Depth boundary: nested associations beyond requested depth are not loaded.
          expect(author1.association_loaded?(:posts)).to be(false)
          expect(author1.association_loaded?(:company)).to be(false)
          expect { author1.association(:posts) }.to raise_error(ValueRecord::Associations::AssociationNotLoadedError)
          expect { author1.association(:company) }.to raise_error(ValueRecord::Associations::AssociationNotLoadedError)

          users.map do |user|
            [
              user.id,
              user.association(:company)&.name,
              user.association(:posts).map { |post| [post.id, post.association(:author).id] }
            ]
          end
        end

        expect(reads.count).to eq(0)
        expect(reads.result).to eq([
          [46, nil, []],
          [45, "Oak Studio", []],
          [44, "Oak Studio", [[4, 44]]],
          [43, "North Press", [[3, 43]]],
          [42, "North Press", [[1, 42], [2, 42]]]
        ])
      end

      it "loads a 3-level nested graph while preserving parent paging and stopping at requested depth" do
        [Company, User, Post].each(&:table_metadata)

        capture = @adapter.capture_queries(include_schema: true) do
          companies = Company.order(:id).limit(2).to_a
          described_class.preload(companies, {users: {posts: :author}})
        end

        # 1 parent query + 3 association queries (users, posts, post authors)
        expect(capture.count).to eq(4)
        companies = capture.result
        expect(companies.map(&:id)).to eq([1, 2])

        reads = @adapter.capture_queries(include_schema: true) do
          first_user = companies.first.association(:users).first
          expect(first_user.id).to eq(42)
          expect(first_user.association_loaded?(:company)).to be(false)

          first_post = first_user.association(:posts).first
          expect(first_post.association(:author).id).to eq(42)
          expect(first_post.association(:author).association_loaded?(:posts)).to be(false)
          expect(first_post.association(:author).association_loaded?(:company)).to be(false)

          companies.map do |company|
            [
              company.id,
              company.association(:users).map do |user|
                [user.id, user.association(:posts).map { |post| [post.id, post.association(:author).id] }]
              end
            ]
          end
        end

        expect(reads.count).to eq(0)
        expect(reads.result).to eq([
          [1, [[42, [[1, 42], [2, 42]]], [43, [[3, 43]]]]],
          [2, [[44, [[4, 44]]], [45, []]]]
        ])
      end

      it "supports deeply mixed sibling and nested arrays" do
        [Company, User, Post].each(&:table_metadata)
        companies = Company.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(companies, {users: [:company, {posts: [:author]}]})
        end

        # 4 association queries: users, user.company, user.posts, post.author
        expect(capture.count).to eq(4)
        north_press = capture.result.first
        user42, user43 = north_press.association(:users)
        expect(user42.association(:company)).to equal(user43.association(:company))
        expect(user42.association(:posts).first.association(:author).id).to eq(42)
      end

      it "merges overlapping sibling paths without querying the same association twice" do
        [Company, User, Post].each(&:table_metadata)
        users = User.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users, [:posts, {posts: [:author, {author: :company}]}])
        end

        # 3 association queries: posts (once), author (once), author.company (once)
        expect(capture.count).to eq(3)
        user42 = capture.result.first
        user43 = capture.result[1]
        post1, post2 = user42.association(:posts)
        post3 = user43.association(:posts).first

        expect(post1.association(:author)).to equal(post2.association(:author))
        expect(post1.association(:author).association(:company)).to equal(
          post3.association(:author).association(:company)
        )
        expect(post1.association(:author).association(:company).name).to eq("North Press")
      end

      it "merges distinct nested branches sharing a parent key into a single query per path" do
        [Company, User, Post].each(&:table_metadata)
        companies = Company.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(companies, [{users: :company}, {users: :posts}])
        end

        # 3 association queries: users (once), user.company (once), user.posts (once)
        expect(capture.count).to eq(3)
        user42 = capture.result.first.association(:users).first
        expect(user42.association(:company).name).to eq("North Press")
        expect(user42.association(:posts).map(&:id)).to eq([1, 2])
      end

      it "preloads nested associations through has_one" do
        @adapter.execute("CREATE TEMP TABLE profiles (id bigint PRIMARY KEY, user_id bigint, contact text)")
        @adapter.execute("INSERT INTO profiles VALUES (1, 42, 'sam@example.com'), (2, 44, 'lee@example.com')")
        schema = @adapter.execute("SELECT pg_my_temp_schema()::regnamespace::text").rows.first.first

        profile_class = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
        profile_class.adapter = @adapter
        profile_class.table_name = "#{schema}.profiles"
        stub_const("Profile", profile_class)
        Profile.belongs_to :user
        User.has_one :profile
        [User, Profile].each(&:table_metadata)

        users = User.order(:id).to_a
        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users, {profile: :user})
        end

        expect(capture.count).to eq(2)
        expect(capture.result[0].association(:profile).association(:user).id).to eq(42)
        expect(capture.result[1].association(:profile)).to be_nil
        expect(capture.result[2].association(:profile).association(:user).id).to eq(44)
        expect(capture.result[0].association(:profile).association(:user).association_loaded?(:profile)).to be(false)
      end

      it "returns a frozen copy with zero queries when given an empty association list" do
        users = User.order(:id).to_a.dup
        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users, [])
        end

        expect(capture.count).to eq(0)
        expect(capture.result).to eq(users).and be_frozen
        expect(users).not_to be_frozen
      end
    end

    describe "empty intermediate short-circuiting" do
      it "runs zero queries for deeper levels when an intermediate has_many returns no rows" do
        [User, Post].each(&:table_metadata)
        users_without_posts = User.where(id: [45, 46]).order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users_without_posts, {posts: :author})
        end

        expect(capture.count).to eq(1)
        expect(capture.application_events.first.sql).to include('"posts"')
        expect(capture.result.map { |user| user.association(:posts) }).to eq([[], []])
        expect(capture.result.map { |user| user.association(:posts) }).to all(be_frozen)
      end

      it "runs zero queries for deeper levels when an intermediate belongs_to has all nil keys" do
        [Company, User].each(&:table_metadata)
        user_without_company = User.where(id: 46).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(user_without_company, {company: :users})
        end

        expect(capture.count).to eq(0)
        expect(capture.result.first.association_loaded?(:company)).to be(true)
        expect(capture.result.first.association(:company)).to be_nil
      end
    end

    describe "bounded key chunking at every level" do
      it "chunks distinct keys at both parent and nested levels without scaling with parent count" do
        [Company, User, Post].each(&:table_metadata)
        companies = Company.order(:id).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(companies, {users: {posts: :author}}, batch_size: 2)
        end

        # Level 1 (users): 3 company keys -> 2 chunks [2, 1]
        # Level 2 (posts): 4 user keys -> 2 chunks [2, 2]
        # Level 3 (author): 3 distinct user_ids across 4 posts -> 2 chunks [2, 1]
        expect(capture.count).to eq(6)
        expect(capture.application_events.map(&:bind_count)).to eq([2, 1, 2, 2, 2, 1])

        loaded = capture.result
        expect(loaded.map { |c| c.association(:users).map(&:id) }).to eq([[42, 43], [44, 45], []])
        user42 = loaded.first.association(:users).first
        post1, post2 = user42.association(:posts)
        expect(user42.association(:posts).map(&:id)).to eq([1, 2])
        expect(post1.association(:author)).to equal(post2.association(:author))
        expect(loaded.first.association(:users)).to be_frozen
        expect(user42.association(:posts)).to be_frozen
      end

      it "scales query count only with distinct key chunks when extra rows are inserted in a transaction" do
        [Company, User, Post].each(&:table_metadata)

        @adapter.execute("BEGIN")
        begin
          @adapter.execute(<<~SQL)
            INSERT INTO posts (id, user_id, title, body, published, lock_version)
            VALUES (10, 42, 'Extra 1', 'Body', true, 0),
                   (11, 43, 'Extra 2', 'Body', true, 0),
                   (12, 45, 'Extra 3', 'Body', true, 0)
          SQL

          users = User.order(:id).to_a
          capture = @adapter.capture_queries(include_schema: true) do
            described_class.preload(users, {posts: :author}, batch_size: 2)
          end

          # Level 1 (posts): 5 distinct user ids -> ceil(5/2) = 3 chunks [2, 2, 1]
          # Level 2 (author): 4 distinct author user_ids across 7 posts -> ceil(4/2) = 2 chunks [2, 2]
          expect(capture.count).to eq(5)
          expect(capture.application_events.map(&:bind_count)).to eq([2, 2, 1, 2, 2])

          by_id = capture.result.each_with_object({}) { |user, map| map[user.id] = user }
          expect(by_id[42].association(:posts).map(&:id)).to eq([1, 2, 10])
          expect(by_id[43].association(:posts).map(&:id)).to eq([3, 11])
          expect(by_id[44].association(:posts).map(&:id)).to eq([4])
          expect(by_id[45].association(:posts).map(&:id)).to eq([12])
          expect(by_id[46].association(:posts)).to eq([]).and be_frozen
        ensure
          @adapter.execute("ROLLBACK")
        end
      end
    end

    describe "upfront nested tree validation" do
      it "rejects invalid nested associations before issuing any SQL and leaves inputs untouched" do
        users = User.order(:id).to_a.dup
        original_snapshot = users.dup

        capture = @adapter.capture_queries(include_schema: true) do
          expect { described_class.preload(users, {posts: :bogus}) }
            .to raise_error(ValueRecord::Associations::AssociationError, /bogus.*Post/)

          expect { described_class.preload(users, [:company, {posts: {author: :bogus}}]) }
            .to raise_error(ValueRecord::Associations::AssociationError, /bogus.*User/)
        end

        expect(capture.count).to eq(0)
        expect(users).not_to be_frozen
        expect(users.map(&:object_id)).to eq(original_snapshot.map(&:object_id))
        expect(users).to all(satisfy { |user| !user.association_loaded?(:company) && !user.association_loaded?(:posts) })
      end

      it "rejects invalid spec shapes and duplicate leaves before issuing any SQL" do
        users = User.where(id: 42).to_a

        capture = @adapter.capture_queries(include_schema: true) do
          [users, []].each do |page|
            [{}, {posts: {}}, {posts: nil}, {posts: 1}, {1 => :author}].each do |invalid|
              expect { described_class.preload(page, invalid) }
                .to raise_error(ArgumentError, /association/)
            end

            expect { described_class.preload(page, {posts: [:author, "author"]}) }
              .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*author/)

            expect { described_class.preload(page, {:posts => :author, "posts" => :author}) }
              .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*posts/)
          end
        end

        expect(capture.count).to eq(0)
      end
    end
  end

  it "loads value_record/associations without pg, Rails or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/associations"
      result = ValueRecord::Associations::Preloader.preload([], [:company, {posts: :author}])
      abort unless result == [] && result.frozen?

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
