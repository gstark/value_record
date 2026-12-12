# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe "Nested association joins and table aliases" do
  before do
    base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
    stub_const("Company", Class.new(base))
    stub_const("User", Class.new(base))
    stub_const("Post", Class.new(base))

    Company.has_many :users
    User.belongs_to :company
    User.has_many :posts
    Post.belongs_to :user
  end

  describe "nested hash and array join specifications" do
    it "compiles nested hashes, arrays, and mixed positional join arguments" do
      expect(User.joins([:company, :posts]).to_sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'INNER JOIN "companies" ON "companies"."id" = "users"."company_id" ' \
        'INNER JOIN "posts" ON "posts"."user_id" = "users"."id"'
      )

      expect(Post.joins(user: :company).to_sql).to eq(
        'SELECT "posts".* FROM "posts" ' \
        'INNER JOIN "users" ON "users"."id" = "posts"."user_id" ' \
        'INNER JOIN "companies" ON "companies"."id" = "users"."company_id"'
      )

      expect(Company.joins(users: :posts).to_sql).to eq(
        'SELECT "companies".* FROM "companies" ' \
        'INNER JOIN "users" ON "users"."company_id" = "companies"."id" ' \
        'INNER JOIN "posts" ON "posts"."user_id" = "users"."id"'
      )

      expect(Post.left_joins(user: [:company]).to_sql).to eq(
        'SELECT "posts".* FROM "posts" ' \
        'LEFT OUTER JOIN "users" ON "users"."id" = "posts"."user_id" ' \
        'LEFT OUTER JOIN "companies" ON "companies"."id" = "users"."company_id"'
      )

      expect(Post.left_outer_joins(user: :company)).to eq(Post.left_joins(user: :company))
    end

    it "reuses identical paths and supports mixed inner prefix with left nested leaf" do
      reused = Post.joins(:user).joins(user: :company)
      expect(reused).to eq(Post.joins(user: :company))
      expect(reused.joins_values.map(&:path)).to eq([[:user], [:user, :company]])
      expect(reused.joins_values.map(&:path)).to all(be_frozen)

      mixed = Post.joins(:user).left_joins(user: :company)
      expect(mixed.to_sql).to eq(
        'SELECT "posts".* FROM "posts" ' \
        'INNER JOIN "users" ON "users"."id" = "posts"."user_id" ' \
        'LEFT OUTER JOIN "companies" ON "companies"."id" = "users"."company_id"'
      )
      expect(mixed.left_joins(user: :company)).to eq(mixed)
    end

    it "rejects empty containers, malformed nested entries, unknown nested associations, and conflicting leaf types" do
      [
        {},
        [],
        {user: {}},
        {user: []},
        {user: nil},
        {user: 123},
        {user: ""},
        {123 => :company},
        [:user, {}],
        [:user, []]
      ].each do |invalid|
        expect { Post.joins(invalid) }.to raise_error(ArgumentError)
        expect { Post.left_joins(invalid) }.to raise_error(ArgumentError)
      end

      expect { Post.joins(user: :missing) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)
      expect { Post.joins(missing: :company) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*Post/)
      expect { Post.joins(user: [:company, :missing]) }.to raise_error(ValueRecord::Associations::UnknownAssociationError, /missing.*User/)
      expect { Post.joins(user: :company).left_joins(user: :company) }.to raise_error(ArgumentError, /company/)
      expect { Post.joins(user: :company).left_joins(:user) }.to raise_error(ArgumentError, /user/)
      expect { Post.joins(:user).left_joins(user: :company).joins(user: :company) }.to raise_error(ArgumentError, /company/)
    end

    it "snapshots mutable nested keys and values without mutating parent relations" do
      key = +"user"
      value = +"company"
      base = Post.all
      joined = base.joins(key => value)
      key.clear
      value.clear

      expect(base.joins_values).to be_empty
      expect(joined).to eq(Post.joins(user: :company))
      expect(joined.joins_values).to be_frozen.and all(be_frozen)
    end
  end

  describe "deterministic table aliasing for self-joins and repeated paths" do
    before do
      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      stub_const("Employee", Class.new(base))
      stub_const("Ticket", Class.new(base))

      Employee.belongs_to :manager, class_name: "Employee"
      Employee.has_many :reports, class_name: "Employee", foreign_key: :manager_id

      Ticket.belongs_to :author, class_name: "User"
      Ticket.belongs_to :reviewer, class_name: "User"
      Post.belongs_to :author, class_name: "User", foreign_key: :user_id
      Post.belongs_to :reviewer, class_name: "User", foreign_key: :reviewer_id
    end

    it "allocates deterministic aliases for 1-level, 2-level, and 3-level self-joins" do
      one_level = Employee.joins(:manager)
      expect(one_level.to_sql).to eq(
        'SELECT "employees".* FROM "employees" ' \
        'INNER JOIN "employees" "managers_employees" ON "managers_employees"."id" = "employees"."manager_id"'
      )
      join = one_level.joins_values.first
      expect(join.path).to eq([:manager])
      expect(join.table_name).to eq("employees")
      expect(join.table_alias).to eq("managers_employees")
      expect(join.parent_alias).to eq("employees")
      expect(join.table).to be_frozen
      expect(join.table.relation).to be_frozen
      expect(join.table.name).to be_frozen

      two_level = Employee.joins(manager: :manager)
      expect(two_level.to_sql).to eq(
        'SELECT "employees".* FROM "employees" ' \
        'INNER JOIN "employees" "managers_employees" ON "managers_employees"."id" = "employees"."manager_id" ' \
        'INNER JOIN "employees" "managers_employees_2" ON "managers_employees_2"."id" = "managers_employees"."manager_id"'
      )
      expect(two_level.joins_values.map(&:path)).to eq([[:manager], [:manager, :manager]])
      expect(two_level.joins_values.map(&:table_alias)).to eq(["managers_employees", "managers_employees_2"])
      expect(two_level.joins_values.map(&:parent_alias)).to eq(["employees", "managers_employees"])

      three_level = Employee.left_joins(manager: {manager: :manager})
      expect(three_level.to_sql).to include(
        'LEFT OUTER JOIN "employees" "managers_employees_3" ON "managers_employees_3"."id" = "managers_employees_2"."manager_id"'
      )
    end

    it "handles has_many self-joins without double-pluralizing the association name" do
      relation = Employee.joins(reports: :reports)
      expect(relation.to_sql).to eq(
        'SELECT "employees".* FROM "employees" ' \
        'INNER JOIN "employees" "reports_employees" ON "reports_employees"."manager_id" = "employees"."id" ' \
        'INNER JOIN "employees" "reports_employees_2" ON "reports_employees_2"."manager_id" = "reports_employees"."id"'
      )
    end

    it "aliases repeated non-base tables and chains nested joins off the parent alias" do
      ticket_roles = Ticket.joins(:author, :reviewer)
      expect(ticket_roles.to_sql).to eq(
        'SELECT "tickets".* FROM "tickets" ' \
        'INNER JOIN "users" ON "users"."id" = "tickets"."author_id" ' \
        'INNER JOIN "users" "reviewers_tickets" ON "reviewers_tickets"."id" = "tickets"."reviewer_id"'
      )
      expect(Ticket.joins(:author).joins(:reviewer)).to eq(ticket_roles)

      nested_from_alias = User.joins(posts: {author: :company})
      expect(nested_from_alias.to_sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'INNER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
        'INNER JOIN "users" "authors_posts" ON "authors_posts"."id" = "posts"."user_id" ' \
        'INNER JOIN "companies" ON "companies"."id" = "authors_posts"."company_id"'
      )

      both_roles_under_user = User.joins(posts: [:author, :reviewer])
      expect(both_roles_under_user.to_sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'INNER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
        'INNER JOIN "users" "authors_posts" ON "authors_posts"."id" = "posts"."user_id" ' \
        'INNER JOIN "users" "reviewers_posts" ON "reviewers_posts"."id" = "posts"."reviewer_id"'
      )

      mixed_positional = User.joins(:company, posts: :author)
      expect(mixed_positional.to_sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'INNER JOIN "companies" ON "companies"."id" = "users"."company_id" ' \
        'INNER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
        'INNER JOIN "users" "authors_posts" ON "authors_posts"."id" = "posts"."user_id"'
      )

      deep_left_nested = User.left_joins(posts: {user: :company})
      expect(deep_left_nested.to_sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'LEFT OUTER JOIN "posts" ON "posts"."user_id" = "users"."id" ' \
        'LEFT OUTER JOIN "users" "users_posts" ON "users_posts"."id" = "posts"."user_id" ' \
        'LEFT OUTER JOIN "companies" ON "companies"."id" = "users_posts"."company_id"'
      )
    end

    it "preserves deterministic aliasing across merge, deduplication, or, and, unscope, and except" do
      merged_same = Post.joins(user: :company).merge(Post.joins(user: :company))
      expect(merged_same).to eq(Post.joins(user: :company))

      merged_roles = Ticket.joins(:author).merge(Ticket.joins(reviewer: :company))
      expect(merged_roles).to eq(Ticket.joins(:author, reviewer: :company))
      expect(merged_roles.to_sql).to eq(
        'SELECT "tickets".* FROM "tickets" ' \
        'INNER JOIN "users" ON "users"."id" = "tickets"."author_id" ' \
        'INNER JOIN "users" "reviewers_tickets" ON "reviewers_tickets"."id" = "tickets"."reviewer_id" ' \
        'INNER JOIN "companies" ON "companies"."id" = "reviewers_tickets"."company_id"'
      )

      merged_self = Employee.joins(manager: :manager).merge(Employee.joins(reports: :manager))
      expect(merged_self).to eq(Employee.joins(manager: :manager).joins(reports: :manager))
      expect(merged_self.joins_values.map(&:table_alias)).to eq(
        ["managers_employees", "managers_employees_2", "reports_employees", "managers_employees_3"]
      )

      left = Employee.joins(manager: :manager).where(id: 1)
      right = Employee.joins(:manager).joins(manager: :manager).where(id: 2)
      expect(left.or(right).to_sql).to include('"employees"."id" = $1 OR "employees"."id" = $2')
      expect(left.and(right).to_sql).to include('"employees"."id" = $1 AND "employees"."id" = $2')
      expect(left.unscope(:joins)).to eq(Employee.where(id: 1))
      expect(left.except(:joins)).to eq(Employee.where(id: 1))
    end
  end

  describe "qualified hash filters and ambiguous table references" do
    before do
      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      stub_const("Employee", Class.new(base))
      stub_const("Ticket", Class.new(base))

      Employee.belongs_to :manager, class_name: "Employee"
      Ticket.belongs_to :author, class_name: "User"
      Ticket.belongs_to :reviewer, class_name: "User"
    end

    it "qualifies predicates by unaliased nested table name and explicit alias name" do
      nested = Post.joins(user: :company).where(companies: {name: "North Press"})
      expect(nested.to_sql).to end_with('WHERE "companies"."name" = $1')

      self_joined = Employee.joins(manager: :manager).where(
        employees: {active: true},
        managers_employees: {active: true},
        managers_employees_2: {active: false}
      )
      expect(self_joined.to_sql).to end_with(
        'WHERE "employees"."active" = $1 AND "managers_employees"."active" = $2 AND "managers_employees_2"."active" = $3'
      )

      negated = Employee.joins(:manager).where.not(managers_employees: {id: nil})
      expect(negated.to_sql).to end_with('WHERE "managers_employees"."id" IS NOT NULL')

      replaced = self_joined.rewhere(managers_employees: {active: false})
      expect(replaced.to_sql).to end_with(
        'WHERE "employees"."active" = $1 AND "managers_employees_2"."active" = $2 AND "managers_employees"."active" = $3'
      )
      expect(replaced.compiled_query.binds).to eq([true, false, false])

      unscoped = self_joined.unscope(where: {managers_employees: :active})
      expect(unscoped.to_sql).to end_with(
        'WHERE "employees"."active" = $1 AND "managers_employees_2"."active" = $2'
      )
    end

    it "raises an explicit ArgumentError when referencing a non-base table joined via multiple paths" do
      ambiguous = Ticket.joins(:author, :reviewer)
      expect(ambiguous.where(reviewers_tickets: {active: true}).to_sql).to end_with('WHERE "reviewers_tickets"."active" = $1')

      expect { ambiguous.where(users: {active: true}) }.to raise_error(ArgumentError, /ambiguous.*users.*reviewers_tickets/i)
      expect { ambiguous.where.not(users: {active: true}) }.to raise_error(ArgumentError, /ambiguous.*users/i)
      expect { ambiguous.rewhere(users: {active: true}) }.to raise_error(ArgumentError, /ambiguous.*users/i)
    end

    it "still treats the base table name as unambiguous in self-joins" do
      relation = Employee.joins(:manager).where(employees: {active: true}, managers_employees: {active: false})
      expect(relation.to_sql).to end_with('WHERE "employees"."active" = $1 AND "managers_employees"."active" = $2')
    end

    it "checks duplicate columns per effective table alias" do
      relation = Employee.joins(:manager)
      expect { relation.where(active: true, managers_employees: {active: false}) }.not_to raise_error
      expect { relation.where(active: true, employees: {active: false}) }.to raise_error(ArgumentError, /Duplicate column.*active/)
      expect {
        relation.where(:managers_employees => {active: true}, "managers_employees" => {active: false})
      }.to raise_error(ArgumentError, /Duplicate column.*active.*managers_employees/)
    end
  end

  describe "PostgreSQL integration" do
    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @connection = connection
        @adapter = ValueRecord::Adapter.from_connection(connection)
        @connection.exec("BEGIN")
        begin
          example.run
        ensure
          @connection.exec("ROLLBACK")
        end
      end
    end

    before do
      Company.adapter = @adapter
      User.adapter = @adapter
      Post.adapter = @adapter
    end

    it "executes nested company/user/post inner, left, and reused-path queries without loading associations" do
      north_press_posts = Post.joins(user: :company).where(companies: {name: "North Press"}).order(:id)
      capture = @adapter.capture_queries { north_press_posts.to_a }
      expect(capture.count).to eq(1)
      expect(capture.result.map(&:id)).to eq([1, 2, 3])
      capture.result.each do |post|
        expect(post).to be_a(Post).and be_frozen
        expect(post.association_loaded?(:user)).to be(false)
      end

      published_companies = Company.joins(users: :posts).where(posts: {published: true}).distinct.order(:id)
      expect(published_companies.to_a.map(&:id)).to eq([1])

      all_companies_left = Company.left_joins(users: :posts).order(:id)
      expect(all_companies_left.to_a.map(&:id)).to eq([1, 1, 1, 2, 2, 3])
      expect(all_companies_left.where(posts: {id: nil}).distinct.to_a.map(&:id)).to eq([2, 3])

      reused = Post.joins(:user).joins(user: :company).where(companies: {name: "Oak Studio"}).order(:id)
      expect(reused.to_sql.scan("INNER JOIN").size).to eq(2)
      expect(reused.to_a.map(&:id)).to eq([4])

      merged = Post.joins(user: :company).merge(Post.joins(user: :company)).where(companies: {id: "01"}).order(:id)
      expect(merged.to_sql.scan("INNER JOIN").size).to eq(2)
      expect(merged.compiled_query.binds).to eq(["1"])
      expect(merged.to_a.map(&:id)).to eq([1, 2, 3])

      mixed = Post.joins(:user).left_joins(user: :company).where(companies: {name: "North Press"}).order(:id)
      expect(mixed.to_sql).to include('INNER JOIN "users"').and include('LEFT OUTER JOIN "companies"')
      expect(mixed.to_a.map(&:id)).to eq([1, 2, 3])
    end

    it "executes 1-level, 2-level, and left-join self-joins with cached real-table schema codecs" do
      @connection.exec(<<~SQL)
        CREATE TABLE employees (
          id bigint PRIMARY KEY,
          name text NOT NULL,
          manager_id bigint REFERENCES employees(id),
          active boolean NOT NULL DEFAULT true
        );
        INSERT INTO employees (id, name, manager_id, active) VALUES
          (1, 'Dana', NULL, true),
          (2, 'Eli', 1, true),
          (3, 'Fran', 2, true),
          (4, 'Gus', 2, false),
          (5, 'Hana', NULL, false);
      SQL

      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      employee_class = stub_const("Employee", Class.new(base))
      employee_class.adapter = @adapter
      employee_class.belongs_to :manager, class_name: "Employee"
      employee_class.has_many :reports, class_name: "Employee", foreign_key: :manager_id

      # 1-level inner self-join with typed predicates on both base and alias.
      managed_by_active = employee_class.joins(:manager)
        .where(employees: {active: true}, managers_employees: {id: ["01", 2], active: true})
        .order(:id)
      expect(managed_by_active.compiled_query.binds).to eq(["t", "1", "2", "t"])
      expect(managed_by_active.to_a.map(&:id)).to eq([2, 3])
      expect(employee_class.schema_cache.cached?("employees")).to be(true)
      expect(employee_class.schema_cache.cached?("managers_employees")).to be(false)

      # Second aliased predicate reuses cached schema metadata with zero schema queries.
      schema_capture = @adapter.capture_queries(include_schema: true) do
        employee_class.joins(manager: :manager)
          .where(managers_employees: {active: true}, managers_employees_2: {id: "01"})
          .order(:id)
          .to_a
      end
      expect(schema_capture.schema_events).to be_empty
      expect(schema_capture.count).to eq(1)
      expect(schema_capture.result.map(&:id)).to eq([3, 4])
      schema_capture.result.each do |employee|
        expect(employee).to be_a(employee_class).and be_frozen
        expect(employee.association_loaded?(:manager)).to be(false)
      end

      # Left self-join finds top-level employees with NULL manager.
      top_level = employee_class.left_joins(:manager).where(managers_employees: {id: nil}).order(:id)
      expect(top_level.to_a.map(&:id)).to eq([1, 5])
    end

    it "binds users column codecs independently across two user-role joins and rejects ambiguous users filter" do
      @connection.exec(<<~SQL)
        CREATE TABLE tickets (
          id bigint PRIMARY KEY,
          title text NOT NULL,
          author_id bigint NOT NULL REFERENCES users(id),
          reviewer_id bigint NOT NULL REFERENCES users(id)
        );
        INSERT INTO tickets (id, title, author_id, reviewer_id) VALUES
          (10, 'Spec', 42, 43),
          (11, 'Draft', 42, 44),
          (12, 'Review', 44, 42);
      SQL

      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      ticket_class = stub_const("Ticket", Class.new(base))
      ticket_class.adapter = @adapter
      ticket_class.belongs_to :author, class_name: "User"
      ticket_class.belongs_to :reviewer, class_name: "User"
      User.has_many :authored_tickets, class_name: "Ticket", foreign_key: :author_id

      # Filter author before adding reviewer, then filter reviewer by explicit alias.
      filtered = ticket_class.joins(:author)
        .where(users: {id: "042", active: true})
        .joins(:reviewer)
        .where(reviewers_tickets: {active: false})
        .order(:id)
      expect(filtered.compiled_query.binds).to eq(["42", "t", "f"])
      expect(filtered.to_a.map(&:id)).to eq([11])
      expect(ticket_class.schema_cache.cached?("users")).to be(true)
      expect(ticket_class.schema_cache.cached?("reviewers_tickets")).to be(false)

      # Both roles aliased independently when joined from base users table.
      under_users = User.joins(authored_tickets: [:author, :reviewer])
        .where(authors_tickets: {id: "042"}, reviewers_tickets: {id: "043", active: true})
        .order(:id)
      expect(under_users.compiled_query.binds).to eq(["42", "43", "t"])
      expect(under_users.to_a.map(&:id)).to eq([42])

      # Ambiguous reference to real table name "users" raises ArgumentError with zero SQL.
      ambiguous_capture = @adapter.capture_queries(include_schema: true) do
        expect { ticket_class.joins(:author, :reviewer).where(users: {active: true}) }
          .to raise_error(ArgumentError, /ambiguous.*users.*reviewers_tickets/i)
      end
      expect(ambiguous_capture.count).to eq(0)

      # Unknown column on aliased table raises UnknownColumnError naming the alias.
      expect { ticket_class.joins(:author, :reviewer).where(reviewers_tickets: {missing: 1}) }
        .to raise_error(ValueRecord::UnknownColumnError, /missing.*reviewers_tickets/)
    end
  end

  it "compiles nested and aliased joins offline without pg, Rails, or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record"

      base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
      Object.const_set(:IsoCompany, Class.new(base) { self.table_name = "companies" })
      Object.const_set(:IsoUser, Class.new(base) { self.table_name = "users" })
      Object.const_set(:IsoPost, Class.new(base) { self.table_name = "posts" })

      IsoUser.belongs_to :company, class_name: "IsoCompany"
      IsoUser.belongs_to :manager, class_name: "IsoUser"
      IsoPost.belongs_to :author, class_name: "IsoUser", foreign_key: :user_id
      IsoPost.belongs_to :reviewer, class_name: "IsoUser", foreign_key: :reviewer_id

      sql = IsoUser.joins(manager: :manager).where(managers_users_2: {active: true}).to_sql
      abort "Unexpected self-join SQL: #{sql}" unless sql.include?('"users" "managers_users"') && sql.include?('"managers_users_2"."active" = $1')

      nested_sql = IsoPost.left_joins(author: :company).joins(:reviewer).where(reviewers_posts: {active: true}).to_sql
      abort "Unexpected nested SQL: #{nested_sql}" unless nested_sql.include?('"users" "reviewers_posts"')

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
