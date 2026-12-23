# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe ValueRecord::Associations::Preloader do
  describe "PostgreSQL preloading" do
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
      stub_const("Profile", Class.new(base))
      stub_const("User", Class.new(base))
      User.belongs_to :company
    end

    it "loads one frozen company for one user without changing the input" do
      user = User.where(id: 42).to_a.first
      parents = [user]
      capture = @adapter.capture_queries { described_class.preload(parents, :company) }

      expect(capture.count).to eq(1)
      expect(capture.result).to eq([user]).and be_frozen
      loaded = capture.result.first
      expect(loaded).not_to equal(user)
      expect(loaded).to be_frozen
      expect(loaded).to be_persisted
      expect(loaded.loaded_associations).to be_frozen
      expect(loaded.association(:company)).to have_attributes(id: 1, name: "North Press").and be_frozen
      expect(loaded.association(:company).name).to be_frozen
      expect(parents).not_to be_frozen
      expect(parents.first).to equal(user)
      expect(user.association_loaded?(:company)).to be(false)
    end

    it "fetches distinct non-nil company keys once and shares companies in descending user order" do
      User.table_metadata
      Company.table_metadata
      capture = @adapter.capture_queries(include_schema: true) do
        described_class.new.preload(User.order(id: :desc).to_a, "company")
      end
      expect(capture.count).to eq(2)
      expect(capture.application_events.last.sql).to end_with('"companies"."id" = ANY($1::int8[])')
      users = capture.result
      expect(users.map(&:id)).to eq([46, 45, 44, 43, 42])

      reads = @adapter.capture_queries(include_schema: true) do
        users.map do |user|
          expect(user.association_loaded?(:company)).to be(true)
          user.association(:company)
        end
      end
      expect(reads.count).to eq(0)
      expect(reads.result.map { |company| company&.id }).to eq([nil, 2, 2, 1, 1])
      expect(reads.result[3]).to equal(reads.result[4])
    end

    it "marks all nil foreign keys as loaded without querying even the schema" do
      user = User.where(id: 46).to_a.first
      capture = @adapter.capture_queries(include_schema: true) do
        described_class.preload([user, user], :company)
      end

      expect(capture.count).to eq(0)
      expect(capture.result.size).to eq(2)
      capture.result.each do |loaded|
        expect(loaded.association_loaded?(:company)).to be(true)
        expect(loaded.association(:company)).to be_nil
      end
    end

    it "batches three distinct keys in two queries while preserving duplicates and changes" do
      users = User.order(:id).to_a
      reassigned = users.first.with(company_id: 3)
      capture = @adapter.capture_queries do
        described_class.preload([reassigned, *users], :company, batch_size: 2)
      end

      expect(capture.application_events.map(&:bind_count)).to eq([2, 1])
      expect(capture.result.map { |user| user.association(:company)&.id }).to eq([3, 1, 1, 2, 2, nil])
      expect(capture.result.first.changes).to eq(company_id: [1, 3])
    end

    it "requires a positive integer batch size" do
      [nil, 0, -1, 1.5, "2"].each do |size|
        expect { described_class.new(batch_size: size) }.to raise_error(ArgumentError, /batch_size/)
      end
    end

    it "rejects duplicate has_one rows without disclosing key values" do
      User.has_one :post
      users = User.where(id: [42, 43]).to_a
      expect { described_class.preload(users, :post) }
        .to raise_error(ValueRecord::Associations::AmbiguousHasOneError) do |error|
          expect(error).to be_a(ValueRecord::Associations::AssociationError)
          expect(error.message).to include("User", "post", "Post")
          expect(error.message).not_to match(/\d/)
        end
    end

    it "returns a frozen empty page without follow-up queries" do
      parents = User.limit(0).to_a
      capture = @adapter.capture_queries(include_schema: true) do
        described_class.preload(parents, [:company, :profile])
      end
      expect(capture.count).to eq(0)
      expect(capture.result).to eq([]).and be_frozen
    end

    it "requires an array of records of exactly one model before querying" do
      users = User.where(id: 42).to_a
      company = Company.where(id: 1).to_a.first
      capture = @adapter.capture_queries(include_schema: true) do
        [nil, User.all, users.first, [Object.new], [*users, company]].each do |invalid|
          expect { described_class.preload(invalid, :company) }.to raise_error(TypeError, /records/)
        end
      end
      expect(capture.count).to eq(0)
    end

    it "validates all names before querying the first association" do
      users = User.where(id: 42).to_a
      capture = @adapter.capture_queries(include_schema: true) do
        expect { described_class.preload(users, [:company, :missing]) }
          .to raise_error(ValueRecord::Associations::AssociationError, /missing.*User/)
        [users, []].each do |page|
          expect { described_class.preload(page, [:company, "company"]) }
            .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*company/)
          [nil, 1, [:company, {}]].each do |invalid|
            expect { described_class.preload(page, invalid) }.to raise_error(ArgumentError, /association/)
          end
        end
      end
      expect(capture.count).to eq(0)
    end

    it "keeps the declared order of a has_many, sorted by PostgreSQL, with the primary key last" do
      User.has_many :posts, order: :title
      User.has_many :newest, class_name: "Post", order: [:published, :title]

      @adapter.transaction do
        rows = [["zeta", true], ["Alpha", true], ["alpha", false], ["b-1", false], ["alpha", true]]
        rows.each_with_index do |(title, published), index|
          @adapter.execute("INSERT INTO posts (id, user_id, title, published, created_at, updated_at) " \
            "VALUES ($1, 46, $2, $3, now(), now())", [100 - index, title, published])
        end

        loaded = nil
        capture = @adapter.capture_queries { loaded = User.where(id: 46).preload(:posts, :newest).to_a.first }

        expect(capture.count).to eq(3)
        expect(loaded.association(:posts).map(&:id)).to eq(Post.where(user_id: 46).order(:title, :id).to_a.map(&:id))
        expect(loaded.association(:newest).map(&:id)).to eq(Post.where(user_id: 46).order(:published, :title, :id).to_a.map(&:id))
        raise ValueRecord::Rollback
      end
    end

    it "keeps the rows that a model's own `all` permits, for one association and for many" do
      User.has_many :posts
      Post.define_singleton_method(:all) { super().where(published: true) }
      Company.define_singleton_method(:all) { super().where(name: "Another") }
      users = User.where(id: 42)
      expected = Post.where(user_id: 42).to_a.map(&:id)
      expect(expected).to eq([1])

      [users.preload(:posts), users.preload(:posts, :company)].each do |relation|
        expect(relation.to_a.first.association(:posts).map(&:id)).to eq(expected)
      end

      [users.preload(:company), users.preload(:posts, :company)].each do |relation|
        expect(relation.to_a.first.association(:company)).to be_nil
      end
      expect(described_class.preload(users.to_a, [:posts, :company]).first.association(:posts).map(&:id)).to eq(expected)
    end

    it "refuses an order on a single association" do
      expect { User.belongs_to :other, class_name: "User", order: :id }
        .to raise_error(ValueRecord::Associations::InvalidAssociationError, /unsupported association option\(s\): order/)
    end

    it "reports an order column that the table does not have" do
      User.has_many :posts, order: :missing
      expect { User.where(id: 42).preload(:posts).to_a }.to raise_error(ValueRecord::InvalidStatementError)
    end

    it "loads has_many alongside belongs_to in one query per association" do
      User.has_many :posts
      [User, Company, Post].each(&:table_metadata)
      users = User.where(id: 42).to_a
      capture = @adapter.capture_queries(include_schema: true) do
        described_class.preload(users, [:company, :posts])
      end
      expect(capture.count).to eq(2)
      loaded = capture.result.first
      expect(loaded.association(:company)).to have_attributes(id: 1, name: "North Press").and be_frozen
      expect(loaded.association(:posts)).to be_frozen
      expect(loaded.association(:posts).map(&:id)).to eq([1, 2])
    end

    it "uses the target's query configuration without copying the owner adapter" do
      users = User.where(id: 42).to_a
      Company.adapter = nil
      expect { described_class.preload(users, :company) }
        .to raise_error(ValueRecord::ConfigurationError, /Company/)
      expect(Company.adapter).to be_nil
    end

    it "reports a target without querying support as a configuration error" do
      users = User.where(id: 42).to_a
      User.belongs_to :employer, foreign_key: :company_id
      stub_const("Employer", Class.new(ValueRecord::Record))
      expect { described_class.preload(users, :employer) }
        .to raise_error(ValueRecord::ConfigurationError, /Employer/)
    end

    context "with profiles" do
      before do
        @adapter.execute("CREATE TEMP TABLE profiles (id bigint PRIMARY KEY, user_id bigint, contact text)")
        @adapter.execute(<<~SQL)
          INSERT INTO profiles VALUES (1, 42, 'sam@example.com'), (2, 44, 'lee@example.com'), (3, 99, NULL)
        SQL
        schema = @adapter.execute("SELECT pg_my_temp_schema()::regnamespace::text").rows.first.first
        Profile.table_name = "#{schema}.profiles"
        Profile.belongs_to :user
        User.has_one :profile
      end

      it "loads a dangling foreign key as nil" do
        profiles = Profile.where(id: 3).to_a
        capture = @adapter.capture_queries { described_class.preload(profiles, :user) }
        expect(capture.count).to eq(1)
        expect(capture.result.first.association_loaded?(:user)).to be(true)
        expect(capture.result.first.association(:user)).to be_nil
      end

      it "loads a single matching profile" do
        users = User.where(id: 42).to_a
        capture = @adapter.capture_queries { described_class.preload(users, :profile) }
        expect(capture.count).to eq(1)
        expect(capture.result.first.association(:profile)).to have_attributes(id: 1, user_id: 42).and be_frozen
      end

      it "matches custom has_one keys in page order and skips nil owner keys" do
        User.has_one :contact_profile, class_name: "Profile", primary_key: :email, foreign_key: :contact
        users = User.order(id: :desc).to_a
        Profile.table_metadata
        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(users, :contact_profile)
        end

        expect(capture.count).to eq(1)
        expect(capture.events.first.bind_count).to eq(1)
        expect(capture.events.first.sql).to end_with('"profiles"."contact" = ANY($1::text[])')
        expect(capture.result.map(&:id)).to eq([46, 45, 44, 43, 42])
        expect(capture.result.map { |user| user.association(:contact_profile)&.id }).to eq([nil, nil, 2, nil, 1])
      end

      it "loads both associations for every user with one query per table" do
        [User, Company, Profile].each(&:table_metadata)
        capture = @adapter.capture_queries(include_schema: true) do
          described_class.preload(User.order(:id).to_a, [:company, "profile"])
        end

        expect(capture.count).to eq(3)
        users = capture.result
        expect(users).to be_frozen
        expect(users).to all(be_frozen)
        reads = @adapter.capture_queries(include_schema: true) do
          users.map do |user|
            expect(user.association_loaded?(:company)).to be(true)
            expect(user.association_loaded?(:profile)).to be(true)
            [user.id, user.association(:company)&.id, user.association(:profile)&.id]
          end
        end
        expect(reads.count).to eq(0)
        expect(reads.result).to eq([[42, 1, 1], [43, 1, nil], [44, 2, 2], [45, 2, nil], [46, nil, nil]])
      end
    end
  end

  it "loads the preloader without pg, Rails or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/associations"
      abort unless ValueRecord::Associations::Preloader.preload([], :company).frozen?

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
