# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe "Association filters" do
  before(:context) do
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
  end

  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      begin
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end
  end

  before do
    base = Class.new(ValueRecord::Record)
    base.adapter = @adapter
    %w[User Company Post Employee Ticket].each { |name| stub_const(name, Class.new(base)) }
    User.belongs_to :company
    User.has_many :posts
    Post.belongs_to :user
    Employee.belongs_to :manager, class_name: "Employee"
    Ticket.belongs_to :author, class_name: "User"
    Ticket.belongs_to :reviewer, class_name: "User"
  end

  def create_employees
    @connection.exec(<<~SQL)
      CREATE TABLE employees (id bigint PRIMARY KEY, manager_id bigint, active boolean NOT NULL);
      INSERT INTO employees VALUES (1, NULL, true), (2, 1, false), (3, 2, true), (4, 99, true);
    SQL
  end

  def create_biographies
    stub_const("Biography", Class.new(ValueRecord::Record))
    Biography.primary_key = :code
    User.has_one :profile, class_name: "Biography", primary_key: :email, foreign_key: :owner_email
    @connection.exec(<<~SQL)
      CREATE TABLE biographies (code text PRIMARY KEY, owner_email text UNIQUE);
      INSERT INTO biographies VALUES ('editor', 'sam@example.com');
    SQL
  end

  describe "where.missing" do
    it "builds immutable predicates once per direct path with zero warm schema queries" do
      cold = @adapter.capture_queries(include_schema: true) do
        User.where.missing(:posts, "posts").where.associated(:company)
      end
      expect(cold.application_events).to be_empty
      expect(cold.schema_events.size).to eq(1)

      warm = @adapter.capture_queries(include_schema: true) do
        User.where.missing(:posts, "posts").where.associated(:company)
      end
      expect(warm.count).to eq(0)
      expect(warm.result.to_sql).to end_with('WHERE "posts"."id" IS NULL AND "companies"."id" IS NOT NULL')
      warm.result.where_clause.predicates.each do |predicate|
        expect(predicate).to be_frozen
        expect(predicate.left).to be_frozen
        expect(predicate.right.attribute).to be_frozen
      end
    end

    it "checks the joined key for both null and dangling foreign keys" do
      create_employees
      relation = Employee.where.missing(:manager).order(:id)
      expect(relation.to_sql).to include('LEFT OUTER JOIN "employees" "managers_employees"')
        .and include('WHERE "managers_employees"."id" IS NULL')
      expect(relation.to_a.map(&:id)).to eq([1, 4])
    end

    it "checks the child's primary key for a custom has_one join" do
      create_biographies
      relation = User.where.missing(:profile).order(:id)
      expect(relation.to_sql).to include('ON "biographies"."owner_email" = "users"."email" WHERE "biographies"."code" IS NULL')
      expect(relation.to_a.map(&:id)).to eq([43, 44, 45, 46])
    end

    it "requires all named associations to be missing and leaves them unloaded" do
      capture = @adapter.capture_queries { User.where.missing("company", :posts).to_a }
      expect(capture.count).to eq(1)
      expect(capture.result.map(&:id)).to eq([46])
      expect(capture.result.first.association_loaded?(:company)).to be(false)
      expect(capture.result.first.association_loaded?(:posts)).to be(false)
      expect(User.where.missing(:posts).order(:id).to_a.map(&:id)).to eq([45, 46])
    end

    it "reuses a left join and preserves other joins, filters, order and limit" do
      base = User.joins(:company).left_joins(:posts).where(active: true).order(id: :desc).limit(1)
      relation = base.where.missing(:posts)
      expect(relation.to_sql.scan('LEFT OUTER JOIN "posts"').size).to eq(1)
      expect(relation.to_sql).to include('INNER JOIN "companies"')
        .and end_with('WHERE "users"."active" = $1 AND "posts"."id" IS NULL ORDER BY "users"."id" DESC LIMIT 1')
      expect(relation.to_a.map(&:id)).to eq([45])
      expect(base.to_sql).not_to include("IS NULL")
    end

    it "rejects invalid names and conflicting joins without fetching any schema" do
      count = @adapter.count_queries(include_schema: true) do
        expect { User.where.missing }.to raise_error(ArgumentError, /association/)
        [nil, "", "posts.id", [:posts], {posts: :user}].each do |name|
          expect { User.where.missing(name) }.to raise_error(ArgumentError)
        end
        expect { User.where.missing(:posts, :cars) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /cars/)
        expect { User.joins(:posts).where.missing(:posts) }.to raise_error(ArgumentError, /conflicting join types/)
      end
      expect(count).to eq(0)
    end
  end

  describe "where.associated" do
    it "joins all named associations once and preserves duplicate parents unless distinct" do
      base = User.where(active: true).joins(:posts).order(:id)
      relation = base.where.associated(:company, "posts")
      expect(relation.to_sql.scan('INNER JOIN "posts"').size).to eq(1)
      expect(relation.to_sql).to include('INNER JOIN "companies"')
        .and include('WHERE "users"."active" = $1 AND "companies"."id" IS NOT NULL AND "posts"."id" IS NOT NULL')
      capture = @adapter.capture_queries { relation.to_a }
      expect(capture.count).to eq(1)
      expect(capture.result.map(&:id)).to eq([42, 42, 43])
      capture.result.each do |user|
        expect(user.association_loaded?(:posts)).to be(false)
        expect(user.association_loaded?(:company)).to be(false)
      end
      expect(relation.distinct.to_a.map(&:id)).to eq([42, 43])
    end

    it "keeps an explicit left join and checks the target key for has_one" do
      create_biographies
      relation = User.left_joins(:profile).where.associated(:profile)
      expect(relation.to_sql).to include('LEFT OUTER JOIN "biographies"').and end_with('WHERE "biographies"."code" IS NOT NULL')
      expect(relation.joins_values.size).to eq(1)
      expect(relation.to_a.map(&:id)).to eq([42])
    end

    it "qualifies the target key with the self-join alias" do
      create_employees
      relation = Employee.where.associated(:manager).order(:id)
      expect(relation.to_sql).to include('INNER JOIN "employees" "managers_employees"')
        .and include('WHERE "managers_employees"."id" IS NOT NULL')
      expect(relation.to_a.map(&:id)).to eq([2, 3])
    end

    it "checks the configured belongs_to key for both filters" do
      User.belongs_to :publisher, class_name: "Company", primary_key: :slug, foreign_key: :bio
      @connection.exec("UPDATE users SET bio = 'north-press' WHERE id = 42")
      associated = User.where.associated(:publisher)
      missing = User.where.missing(:publisher).order(:id)
      expect(associated.to_sql).to end_with('ON "companies"."slug" = "users"."bio" WHERE "companies"."slug" IS NOT NULL')
      expect(missing.to_sql).to include('WHERE "companies"."slug" IS NULL')
      expect(associated.to_a.map(&:id)).to eq([42])
      expect(missing.to_a.map(&:id)).to eq([43, 44, 45, 46])
    end

    it "uses the requested paths when the same table has two roles" do
      relation = Ticket.where.associated(:author).where.missing(:reviewer)
      expect(relation.to_sql).to end_with('WHERE "users"."id" IS NOT NULL AND "reviewers_tickets"."id" IS NULL')
    end

    it "validates direct association names without SQL" do
      count = @adapter.count_queries(include_schema: true) do
        expect { User.where.associated }.to raise_error(ArgumentError, /association/)
        expect { User.where.associated(nil) }.to raise_error(ArgumentError)
        expect { User.where.associated(posts: :user) }.to raise_error(ArgumentError)
        expect { User.where.associated(:company, :cars) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /cars/)
      end
      expect(count).to eq(0)
    end
  end

  describe "merging a foreign scope" do
    before do
      Post.scope :published, -> { where(published: true) }
      User.scope :active, -> { where(active: true) }
    end

    it "applies a named scope to an inner join and still returns only base records" do
      relation = User.joins(:posts).merge(Post.published).order(:id)
      expect(relation.to_sql).to eq(
        'SELECT "users".* FROM "users" INNER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
        'WHERE "posts"."published" = $1 ORDER BY "users"."id" ASC'
      )
      capture = @adapter.capture_queries { relation.to_a }
      expect(capture.count).to eq(1)
      expect(capture.result.map(&:id)).to eq([42, 43])
      expect(capture.result).to all(be_a(User))
      expect(capture.result.first.association_loaded?(:posts)).to be(false)
    end

    it "combines base and foreign predicates and retains their bind order" do
      relation = User.where(active: true).joins(:company).merge(Company.where(name: "North Press")).order(:id)
      expect(relation.compiled_query.binds).to eq(["t", "North Press"])
      expect(relation.to_a.map(&:id)).to eq([42, 43])
    end

    it "replaces predicates only on the same joined column" do
      base = User.left_joins(:posts).where(id: 42, posts: {id: 2})
      relation = base.merge(Post.where(id: 1))
      expect(relation.to_sql).to end_with('WHERE "users"."id" = $1 AND "posts"."id" = $2')
      expect(relation.compiled_query.binds).to eq(["42", "1"])
      expect(relation.to_a.map(&:id)).to eq([42])
      expect(base.compiled_query.binds).to eq(["42", "2"])
      expect(User.where.missing(:posts).merge(Post.where(id: 3)).to_a.map(&:id)).to eq([43])
    end

    it "keeps a left join and applies its scope in WHERE" do
      relation = User.left_joins(:posts).merge(Post.where(published: true)).order(:id)
      expect(relation.to_sql).to include('LEFT OUTER JOIN "posts"').and include('WHERE "posts"."published" = $1')
      expect(relation.to_a.map(&:id)).to eq([42, 43])
    end

    it "finds the joined table at a nested path" do
      relation = Post.joins(user: :company).merge(Company.where(name: "North Press")).order(:id)
      expect(relation.to_a.map(&:id)).to eq([1, 2, 3])
    end

    it "appends foreign ordering and merges pagination and distinct" do
      base = User.joins(:posts).order(:id).limit(3).offset(0)
      relation = base.merge(Post.order(id: :desc).limit(2).offset(1))
      expect(relation.to_sql).to end_with('ORDER BY "users"."id" ASC, "posts"."id" DESC LIMIT 2 OFFSET 1')
      expect(relation.to_a.map(&:id)).to eq([42, 43])
      expect(base.merge(Post.distinct).to_a.map(&:id)).to eq([42, 43, 44])
    end

    it "propagates none from either side without SQL" do
      count = @adapter.count_queries(include_schema: true) do
        base = User.joins(:posts)
        [base.merge(Post.none), base.none.merge(Post.all)].each do |relation|
          expect(relation.null_relation?).to be(true)
          expect(relation.to_a).to eq([])
        end
      end
      expect(count).to eq(0)
    end

    it "requires one explicit join and reports the aliases of ambiguous paths without SQL" do
      published = Post.published
      active = User.active
      count = @adapter.count_queries(include_schema: true) do
        expect { User.all.merge(published) }.to raise_error(ArgumentError, /posts.*explicitly joined/i)
        expect { User.joins(:posts).except(:joins).merge(published) }.to raise_error(ArgumentError, /posts.*explicitly joined/i)
        expect { Ticket.joins(:author, :reviewer).merge(active) }.to raise_error(ArgumentError, /ambiguous.*users.*reviewers_tickets/i)
      end
      expect(count).to eq(0)
    end

    it "rejects foreign projections and joins instead of changing the base projection or adding tables" do
      base = User.joins(:posts)
      count = @adapter.count_queries(include_schema: true) do
        expect { base.merge(Post.select(:id)) }.to raise_error(ArgumentError, /select/i)
        expect { base.merge(Post.joins(:user)) }.to raise_error(ArgumentError, /joins/i)
        expect { base.merge(Post.left_joins(:user)) }.to raise_error(ArgumentError, /joins/i)
      end
      expect(count).to eq(0)
    end

    it "restricts #and and #or to the same model and table even after a join" do
      base = User.joins(:posts)
      expect { base.and(Post.all) }.to raise_error(ArgumentError, /same model and table/)
      expect { base.or(Post.all) }.to raise_error(ArgumentError, /same model and table/)
    end

    context "with an aliased self-join" do
      before do
        create_employees
        stub_const("Manager", Class.new(Employee))
        Manager.table_name = "employees"
      end

      it "qualifies foreign predicates and ordering without changing the original scope" do
        scope = Manager.where(active: true).order(id: :desc)
        base = Employee.joins(:manager).where(active: false, managers_employees: {active: false})
        merged = base.merge(scope)
        expect(merged.to_sql).to end_with(
          'WHERE "employees"."active" = $1 AND "managers_employees"."active" = $2 ORDER BY "managers_employees"."id" DESC'
        )
        expect(merged.compiled_query.binds).to eq(["f", "t"])
        expect(merged.to_a.map(&:id)).to eq([2])
        expect(scope.to_sql).to end_with('WHERE "employees"."active" = $1 ORDER BY "employees"."id" DESC')
        expect(base.to_a).to be_empty
      end

      it "rewrites grouped predicates and leaves subqueries in their own scope" do
        scope = Manager.where(id: Manager.where(active: true)).or(Manager.where.not(id: [1, 2]))
        merged = Employee.joins(:manager).merge(scope)
        expect(merged.to_sql).to include(
          '("managers_employees"."id" IN (SELECT "employees"."id" FROM "employees" WHERE "employees"."active" = $1) ' \
          'OR "managers_employees"."id" NOT IN ($2, $3))'
        )
        expect(merged.to_a.map(&:id)).to eq([2])
      end

      it "keeps a same-model merge on the base table" do
        relation = Employee.joins(:manager).merge(Employee.where(active: true))
        expect(relation.to_sql).to end_with('WHERE "employees"."active" = $1')
        expect(relation.to_a.map(&:id)).to eq([3])
      end

      it "rejects literal SQL that cannot be safely qualified with a join alias" do
        scope = Manager.where(ValueRecord::SqlExpression.new("employees.active = ?", true))
        expect { Employee.joins(:manager).merge(scope) }.to raise_error(ArgumentError, /SQL.*alias/i)
      end
    end
  end
end
