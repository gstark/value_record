# frozen_string_literal: true

require "bigdecimal"
require "bundler"
require "date"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/associations"
require "value_record/sql_expression"

RSpec.describe ValueRecord::Relation::Calculations do
  def build_model_class(adapter: nil, table: "users", class_name: "User", primary_key: :UNSET)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Associations::Declarations
      extend ValueRecord::Querying

      define_singleton_method(:name) { class_name }
    end
    klass.table_name = table unless table.nil?
    klass.primary_key = primary_key unless primary_key.equal?(:UNSET)
    klass.adapter = adapter unless adapter.nil?
    klass
  end

  def build_associated_models(adapter)
    base = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
    company_class = stub_const("Company", Class.new(base))
    user_class = stub_const("User", Class.new(base))
    post_class = stub_const("Post", Class.new(base))

    company_class.adapter = adapter
    user_class.adapter = adapter
    post_class.adapter = adapter

    company_class.has_many :users
    user_class.belongs_to :company
    user_class.has_many :posts
    post_class.belongs_to :user

    [company_class, user_class, post_class]
  end

  def with_seeded_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK")
    end
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  after(:context) { TestSupport::TestDatabase.reset! }

  describe "#group and #having clauses" do
    it "builds deeply frozen group and having clauses, chains additively, compiles SQL, and formats inspect" do
      user_class = build_model_class(table: "users", class_name: "User")
      company_table = ValueRecord::Arel::Table.new("companies")
      lower_name = ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [user_class.arel_table[:first_name]])
      sql_expr = ValueRecord::SqlExpression.new("COALESCE(bio, ?)", "none")
      having_expr = ValueRecord::SqlExpression.new("COUNT(*) >= ?", 2)
      arel_having = user_class.arel_table[:id].count.lteq(10)

      base = user_class.all
      expect(base.group_values).to eq([]).and be_frozen
      expect(base.having_clause).to eq(ValueRecord::Relation::WhereClause.empty).and be_frozen
      expect(base.group).to equal(base)
      expect(base.having).to equal(base)
      expect(base.having({})).to equal(base)

      grouped = base.group(:company_id).group("active", company_table[:id], lower_name, sql_expr)
      expect(grouped).to be_frozen
      expect(grouped.group_values).to be_frozen
      expect(grouped.group_values).to all(be_frozen)
      expect(grouped.group_values.size).to eq(5)
      expect(base.group_values).to eq([])

      with_having = grouped.having(having_expr).having(arel_having).having(company_id: 1)
      expect(with_having).to be_frozen
      expect(with_having.having_clause).to be_frozen
      expect(with_having.having_clause.predicates).to all(be_frozen)
      expect(with_having.having_clause.predicates.size).to eq(3)
      expect(grouped.having_clause).to be_empty

      expect(with_having.inspect).to include("group=5")
      expect(with_having.inspect).to include("having=3")

      compiled = with_having.compiled_query
      expect(compiled.sql).to eq(
        'SELECT "users".* FROM "users" ' \
        'GROUP BY "users"."company_id", "users"."active", "companies"."id", LOWER("users"."first_name"), COALESCE(bio, $1) ' \
        'HAVING (COUNT(*) >= $2) AND COUNT("users"."id") <= $3 AND "users"."company_id" = $4'
      )
      expect(compiled.binds).to eq(["none", 2, 10, 1])

      expect { base.state.with(group_values: :company_id) }.to raise_error(ArgumentError, /group_values/)
      expect { base.state.with(having_clause: []) }.to raise_error(ArgumentError, /having_clause/)
    end

    it "rejects unsafe group and having inputs with ArgumentError and zero SQL" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)

        queries = adapter.count_queries(include_schema: true) do
          expect { user_class.group("company_id; DROP TABLE users") }.to raise_error(ArgumentError)
          expect { user_class.group("company_id, active") }.to raise_error(ArgumentError)
          expect { user_class.group("public.users.company_id") }.to raise_error(ArgumentError)
          expect { user_class.group("") }.to raise_error(ArgumentError)
          expect { user_class.group(ValueRecord::Arel.sql("company_id")) }.to raise_error(ArgumentError)
          expect { user_class.group(nil) }.to raise_error(ArgumentError)
          expect { user_class.group(123) }.to raise_error(ArgumentError)
          expect { user_class.group(user_class.arel_table[ValueRecord::Arel.star]) }.to raise_error(ArgumentError)
          bad_func = ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [ValueRecord::Arel.sql("first_name")])
          expect { user_class.group(bad_func) }.to raise_error(ArgumentError)

          expect { user_class.having("COUNT(*) > 1") }.to raise_error(ArgumentError)
          expect { user_class.having("1 = 1; DROP TABLE users") }.to raise_error(ArgumentError)
          expect { user_class.having(ValueRecord::Arel.sql("COUNT(*) > 1")) }.to raise_error(ArgumentError)
          expect { user_class.having(nil) }.to raise_error(ArgumentError)
          expect { user_class.having(123) }.to raise_error(ArgumentError)
        end

        expect(queries).to eq(0)
      end
    end

    it "integrates group and having with QueryCombinators (unscope, except, merge, or, and)" do
      user_class = build_model_class(table: "users", class_name: "User")
      having_expr = ValueRecord::SqlExpression.new("COUNT(*) >= ?", 2)
      other_having = ValueRecord::SqlExpression.new("SUM(lock_version) > ?", 0)

      rel = user_class.where(active: true).group(:company_id).having(having_expr)

      expect(rel.unscope(:group).group_values).to eq([])
      expect(rel.unscope(:group).having_clause).to eq(rel.having_clause)
      expect(rel.unscope(:having).having_clause).to be_empty
      expect(rel.unscope(:having).group_values).to eq(rel.group_values)
      expect(rel.except(:group, :having).group_values).to eq([])
      expect(rel.except(:group, :having).having_clause).to be_empty

      merged = rel.merge(user_class.group(:company_id, :active).having(other_having))
      expect(merged.group_values).to eq([user_class.arel_table[:company_id], user_class.arel_table[:active]])
      expect(merged.having_clause.predicates).to eq([having_expr, other_having])

      # Structural compatibility on #or and #and.
      expect {
        user_class.where(active: true).group(:company_id).or(user_class.where(active: false))
      }.to raise_error(ArgumentError, /structurally compatible.*:group/)

      expect {
        user_class.where(active: true).having(having_expr).or(user_class.where(active: false))
      }.to raise_error(ArgumentError, /structurally compatible.*:having/)

      expect {
        user_class.where(active: true).group(:company_id).having(having_expr)
          .and(user_class.where(active: false).group(:company_id))
      }.to raise_error(ArgumentError, /structurally compatible.*:having/)

      compatible_or = user_class.where(active: true).group(:company_id).having(having_expr)
        .or(user_class.where(email: nil).group(:company_id).having(having_expr))
      expect(compatible_or.group_values).to eq([user_class.arel_table[:company_id]])
      expect(compatible_or.having_clause.predicates).to eq([having_expr])

      compatible_and = user_class.where(active: true).group(:company_id).having(having_expr)
        .and(user_class.where(email: nil).group(:company_id).having(having_expr))
      expect(compatible_and.group_values).to eq([user_class.arel_table[:company_id]])
      expect(compatible_and.having_clause.predicates).to eq([having_expr])
    end
  end

  describe "#count" do
    it "counts rows, non-NULL columns, expressions, blocks, and drops unnecessary ORDER BY" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        capture = adapter.capture_queries(include_schema: true) do
          user_class.count
        end
        expect(capture.result).to eql(5)
        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)
        expect(capture.application_events.first.category).to eq(:select)

        expect(user_class.count(:all)).to eql(5)
        expect(user_class.where(active: true).count).to eql(4)
        expect(user_class.where(id: 999_999).count).to eql(0)

        # Ari Patel (id 45) has NULL email.
        expect(user_class.count(:email)).to eql(4)
        expect(user_class.count("email")).to eql(4)
        expect(user_class.count(user_class.arel_table[:email])).to eql(4)
        expect(user_class.select(:email).count).to eql(4)
        expect(user_class.select(email: :user_email).count).to eql(4)

        # SqlExpression inside COUNT.
        expr = ValueRecord::SqlExpression.new("NULLIF(lock_version, ?)", 0)
        expect(user_class.count(expr)).to eql(2)

        # ORDER BY without limit/offset is dropped to avoid PG::GroupingError.
        ordered_capture = adapter.capture_queries do
          user_class.order(id: :desc).count
        end
        expect(ordered_capture.result).to eql(5)
        expect(ordered_capture.application_events.first.sql).not_to include("ORDER BY")

        # Block form evaluates against loaded records and rejects column + block.
        expect(user_class.count { |user| user.lock_version > 0 }).to eql(2)
        expect { user_class.count(:id) { |user| user.active } }.to raise_error(ArgumentError)
        expect { user_class.count(nil) { |user| user.active } }.to raise_error(ArgumentError)
      end
    end

    it "supports distinct counts across columns, primary keys, joins, multi-column select, and keyless models" do
      with_seeded_adapter do |adapter, connection|
        _company_class, user_class, _post_class = build_associated_models(adapter)
        user_class.table_metadata

        # company_id values: 1, 1, 2, 2, NULL -> 2 distinct non-NULL values.
        distinct_col = adapter.capture_queries do
          user_class.distinct.count(:company_id)
        end
        expect(distinct_col.result).to eql(2)
        expect(distinct_col.application_events.first.sql).to match(/\ASELECT(?! DISTINCT) COUNT\(DISTINCT "users"\."company_id"\)/)

        expect(user_class.select(:company_id).distinct.count).to eql(2)

        # select(:company_id).distinct.count(:all) counts distinct rows including NULL (3 rows).
        expect(user_class.select(:company_id).distinct.count(:all)).to eql(3)

        # distinct.count with no select uses primary key COUNT(DISTINCT "users"."id").
        distinct_pk = adapter.capture_queries do
          user_class.joins(:posts).distinct.count
        end
        expect(distinct_pk.result).to eql(3)
        expect(distinct_pk.application_events.first.sql).to include('COUNT(DISTINCT "users"."id")')
        expect(user_class.joins(:posts).count).to eql(4)

        # Multi-column select + distinct wraps in subquery.
        # (Sam, Rivera), (Alex, Lee), (Alex, Lee), (Ari, Patel), (Jo, Kim) -> 4 distinct pairs.
        multi_distinct = adapter.capture_queries do
          user_class.select(:first_name, :last_name).distinct.count
        end
        expect(multi_distinct.result).to eql(4)
        expect(multi_distinct.application_events.first.sql).to include("subquery_for_count")

        # Multi-column select with duplicate column names across joined tables still works.
        joined_multi = user_class.joins(:company)
          .select(user_class.arel_table[:id], ValueRecord::Arel::Table.new("companies")[:id])
          .distinct
          .count
        expect(joined_multi).to eql(4)

        # Multi-column select + distinct + order + limit wraps in subquery cleanly.
        expect(user_class.select(:first_name, :last_name).distinct.order(:first_name).limit(2).count).to eql(2)

        # Keyless model falls back to subquery for distinct.count.
        connection.exec("CREATE TABLE keyless_events (tag text, code integer)")
        connection.exec("INSERT INTO keyless_events (tag, code) VALUES ('a', 1), ('a', 1), ('b', 2)")
        event_class = build_model_class(adapter: adapter, table: "keyless_events", class_name: "KeylessEvent", primary_key: nil)
        expect(event_class.distinct.count).to eql(2)
      end
    end

    it "wraps ungrouped limit and offset queries in a subquery for count" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        limit_capture = adapter.capture_queries do
          user_class.order(:id).limit(2).count
        end
        expect(limit_capture.result).to eql(2)
        expect(limit_capture.application_events.first.sql).to include("subquery_for_count")
        expect(limit_capture.application_events.first.sql).to include("LIMIT 2")

        # First 4 users ordered by id: 42, 43, 44 (non-null email), 45 (NULL email) -> 3 emails.
        expect(user_class.order(:id).limit(4).count(:email)).to eql(3)
        expect(user_class.select(:email).order(:id).limit(4).count).to eql(3)

        # Offset 3 -> users 45 (NULL email), 46 (jo@example.com).
        expect(user_class.order(:id).offset(3).count).to eql(2)
        expect(user_class.order(:id).offset(3).count(:email)).to eql(1)
        expect(user_class.order(:id).limit(2).offset(1).count).to eql(2)

        # Distinct with limit/offset.
        expect(user_class.distinct.order(:company_id).limit(2).count).to eql(2)
        expect(user_class.distinct.order(:id).limit(3).count(:company_id)).to eql(2)
      end
    end
  end

  describe "#sum, #minimum, #maximum, and #average" do
    it "computes typed ungrouped aggregates across integer, bigint, numeric, float, text, date, and timestamptz columns" do
      with_seeded_adapter do |adapter, connection|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        # Integer (int4) sum -> Integer.
        lock_sum = user_class.sum(:lock_version)
        expect(lock_sum).to eql(3)
        expect(lock_sum).to be_an(Integer)

        # Bigint (int8) sum -> PostgreSQL returns numeric OID 1700, decoded to Integer!
        id_sum = user_class.sum(:id)
        expect(id_sum).to eql(220)
        expect(id_sum).to be_an(Integer)

        company_sum = user_class.sum(:company_id)
        expect(company_sum).to eql(6)
        expect(company_sum).to be_an(Integer)

        # Distinct sum and average.
        expect(user_class.distinct.sum(:company_id)).to eql(3)
        distinct_avg = user_class.distinct.average(:company_id)
        expect(distinct_avg).to eq(BigDecimal("1.5"))
        expect(distinct_avg).to be_a(BigDecimal)

        # Average of integer/bigint -> BigDecimal.
        id_avg = user_class.average(:id)
        expect(id_avg).to eq(BigDecimal(44))
        expect(id_avg).to be_a(BigDecimal)

        lock_avg = user_class.average(:lock_version)
        expect(lock_avg).to eq(BigDecimal("0.6"))
        expect(lock_avg).to be_a(BigDecimal)

        # Minimum / maximum across Integer, String, Time.
        expect(user_class.minimum(:id)).to eql(42)
        expect(user_class.maximum(:id)).to eql(46)
        expect(user_class.minimum(:first_name)).to eq("Alex")
        expect(user_class.maximum(:first_name)).to eq("Sam")
        expect(user_class.minimum(:created_at)).to eq(Time.utc(2025, 1, 1))
        expect(user_class.maximum(:created_at)).to eq(Time.utc(2025, 1, 5))

        # SqlExpression in sum.
        expect(user_class.sum(ValueRecord::SqlExpression.new("lock_version * ?", 10))).to eql(30)

        # Empty match & all-NULL column semantics: sum -> 0, min/max/avg -> nil.
        expect(user_class.where(id: 999_999).sum(:id)).to eql(0)
        expect(user_class.where(id: 999_999).minimum(:id)).to be_nil
        expect(user_class.where(id: 999_999).maximum(:id)).to be_nil
        expect(user_class.where(id: 999_999).average(:id)).to be_nil

        expect(user_class.where(id: 46).sum(:company_id)).to eql(0)
        expect(user_class.where(id: 46).minimum(:company_id)).to be_nil
        expect(user_class.where(id: 46).maximum(:company_id)).to be_nil
        expect(user_class.where(id: 46).average(:company_id)).to be_nil

        # Numeric, float4, float8, date, and huge bigint overflow sum.
        connection.exec(<<~SQL)
          CREATE TABLE metrics (
            id bigint PRIMARY KEY,
            amount numeric(12, 2),
            ratio double precision,
            temp real,
            big_val bigint,
            recorded_on date
          )
        SQL
        connection.exec(<<~SQL)
          INSERT INTO metrics (id, amount, ratio, temp, big_val, recorded_on) VALUES
            (1, 10.25, 1.5, 2.5, 4611686018427387904, '2025-01-10'),
            (2, 20.50, 2.5, 3.5, 4611686018427387904, '2025-02-20'),
            (3, NULL, NULL, NULL, NULL, NULL)
        SQL

        metric_class = build_model_class(adapter: adapter, table: "metrics", class_name: "Metric")
        metric_class.table_metadata

        dec_sum = metric_class.sum(:amount)
        expect(dec_sum).to eq(BigDecimal("30.75"))
        expect(dec_sum).to be_a(BigDecimal)

        dec_avg = metric_class.average(:amount)
        expect(dec_avg).to eq(BigDecimal("15.375"))
        expect(dec_avg).to be_a(BigDecimal)

        expect(metric_class.minimum(:amount)).to eq(BigDecimal("10.25")).and be_a(BigDecimal)
        expect(metric_class.maximum(:amount)).to eq(BigDecimal("20.50")).and be_a(BigDecimal)

        float_sum = metric_class.sum(:ratio)
        expect(float_sum).to eq(4.0)
        expect(float_sum).to be_a(Float)

        float_avg = metric_class.average(:ratio)
        expect(float_avg).to eq(2.0)
        expect(float_avg).to be_a(Float)

        real_sum = metric_class.sum(:temp)
        expect(real_sum).to eq(6.0)
        expect(real_sum).to be_a(Float)

        real_avg = metric_class.average(:temp)
        expect(real_avg).to eq(3.0)
        expect(real_avg).to be_a(Float)

        # Bigint sum overflowing 64-bit signed integer still decodes as exact Ruby Integer!
        huge_sum = metric_class.sum(:big_val)
        expect(huge_sum).to eql(2**63)
        expect(huge_sum).to be_an(Integer)

        expect(metric_class.minimum(:recorded_on)).to eq(Date.new(2025, 1, 10))
        expect(metric_class.maximum(:recorded_on)).to eq(Date.new(2025, 2, 20))
      end
    end

    it "wraps ungrouped limit and offset queries in a subquery for sum, minimum, maximum, and average" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        # Users ordered by id: 42, 43, 44, 45, 46.
        expect(user_class.order(:id).limit(2).sum(:id)).to eql(85)
        expect(user_class.order(:id).limit(2).offset(2).sum(:id)).to eql(89)
        expect(user_class.order(:id).offset(3).sum(:id)).to eql(91)
        expect(user_class.order(:id).limit(2).minimum(:id)).to eql(42)
        expect(user_class.order(:id).limit(2).maximum(:id)).to eql(43)
        expect(user_class.order(:id).limit(2).average(:id)).to eq(BigDecimal("42.5")).and be_a(BigDecimal)
        expect(user_class.order(id: :desc).limit(2).minimum(:id)).to eql(45)
        expect(user_class.order(id: :desc).limit(2).maximum(:id)).to eql(46)

        # Ungrouped HAVING filtering out the single row returns 0 / nil cleanly.
        expect(user_class.having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 100)).count).to eql(0)
        expect(user_class.having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 100)).sum(:id)).to eql(0)
        expect(user_class.having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 100)).minimum(:id)).to be_nil
      end
    end
  end

  describe "grouped calculations with group, having, and joins" do
    it "returns frozen Hashes with typed single and multi-column keys, preserving nil keys and all-NULL group semantics" do
      with_seeded_adapter do |adapter|
        company_class, user_class, _post_class = build_associated_models(adapter)
        company_class.table_metadata
        user_class.table_metadata

        # Single group key with nil preserved.
        by_company = user_class.group(:company_id).count
        expect(by_company).to eq(1 => 2, 2 => 2, nil => 1)
        expect(by_company).to be_frozen

        # Multi-column group keys -> frozen Array keys.
        by_company_and_active = user_class.group(:company_id, :active).count
        expect(by_company_and_active).to eq(
          [1, true] => 2,
          [2, true] => 1,
          [2, false] => 1,
          [nil, true] => 1
        )
        expect(by_company_and_active).to be_frozen
        expect(by_company_and_active.keys).to all(be_frozen)

        # Duplicate group column deduplicates to scalar keys.
        expect(user_class.group(:company_id).group(:company_id).count).to eq(1 => 2, 2 => 2, nil => 1)

        # Grouped sum, minimum, maximum, average.
        expect(user_class.group(:company_id).sum(:id)).to eq(1 => 85, 2 => 89, nil => 46)
        expect(user_class.group(:company_id).sum(:id).values).to all(be_an(Integer))
        expect(user_class.group(:company_id).minimum(:id)).to eq(1 => 42, 2 => 44, nil => 46)
        expect(user_class.group(:company_id).maximum(:id)).to eq(1 => 43, 2 => 45, nil => 46)
        expect(user_class.group(:company_id).average(:id)).to eq(
          1 => BigDecimal("42.5"),
          2 => BigDecimal("44.5"),
          nil => BigDecimal(46)
        )

        # HAVING with SqlExpression, Arel predicate, and Hash condition.
        having_sql = user_class.group(:company_id)
          .having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1))
          .count
        expect(having_sql).to eq(1 => 2, 2 => 2)

        having_arel = user_class.group(:company_id)
          .having(user_class.arel_table[:id].count.gteq(2))
          .sum(:id)
        expect(having_arel).to eq(1 => 85, 2 => 89)

        having_hash = user_class.group(:company_id).having(company_id: 1).count
        expect(having_hash).to eq(1 => 2)

        # Group by SqlExpression with binds and NamedFunction.
        by_bio = user_class.group(ValueRecord::SqlExpression.new("COALESCE(bio, ?)", "none")).count
        expect(by_bio).to eq("Editor" => 1, "Designer" => 1, "Illustrator" => 1, "none" => 2)

        lower_first = ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [user_class.arel_table[:first_name]])
        expect(user_class.group(lower_first).count).to eq("sam" => 1, "alex" => 2, "ari" => 1, "jo" => 1)

        # Joins and left_joins with all-NULL group behavior (company 3 has 0 users).
        left_counts = company_class.left_joins(:users).group(:id).count(user_class.arel_table[:id])
        expect(left_counts).to eq(1 => 2, 2 => 2, 3 => 0)

        left_sums = company_class.left_joins(:users).group(:id).sum(user_class.arel_table[:lock_version])
        expect(left_sums).to eq(1 => 2, 2 => 1, 3 => 0)
        expect(left_sums[3]).to eql(0)

        # Joined bigint sum decodes as Integer, not BigDecimal.
        left_id_sums = company_class.left_joins(:users).group(:id).sum(user_class.arel_table[:id])
        expect(left_id_sums).to eq(1 => 85, 2 => 89, 3 => 0)
        expect(left_id_sums.values).to all(be_an(Integer))

        left_mins = company_class.left_joins(:users).group(:id).minimum(user_class.arel_table[:id])
        expect(left_mins).to eq(1 => 42, 2 => 44, 3 => nil)

        left_maxs = company_class.left_joins(:users).group(:id).maximum(user_class.arel_table[:id])
        expect(left_maxs).to eq(1 => 43, 2 => 45, 3 => nil)

        left_avgs = company_class.left_joins(:users).group(:id).average(user_class.arel_table[:id])
        expect(left_avgs).to eq(1 => BigDecimal("42.5"), 2 => BigDecimal("44.5"), 3 => nil)

        # Inner joins + grouped distinct count.
        expect(user_class.joins(:posts).group(:company_id).count).to eq(1 => 3, 2 => 1)
        expect(user_class.joins(:posts).group(:company_id).distinct.count).to eq(1 => 2, 2 => 1)

        # Grouped order, limit, offset apply to groups.
        ordered_groups = user_class.where.not(company_id: nil).group(:company_id).order(:company_id).limit(1).count
        expect(ordered_groups).to eq(1 => 2)

        offset_groups = user_class.where.not(company_id: nil).group(:company_id).order(:company_id).limit(1).offset(1).count
        expect(offset_groups).to eq(2 => 2)

        # Foreign scope merge with group and having.
        merged_counts = company_class.joins(:users).merge(user_class.group(:company_id).having(company_id: 1)).count
        expect(merged_counts).to eq(1 => 2)

        # Querying delegation on model class, absent on record instances.
        %i[group having count sum minimum maximum average].each do |method_name|
          expect(user_class).to respond_to(method_name)
        end
        record = user_class.first
        %i[group having count sum minimum maximum average].each do |method_name|
          expect(record).not_to respond_to(method_name)
        end
      end
    end
  end

  describe "zero record instantiation, short-circuiting, and validation" do
    it "never calls RowMapper or instantiates Record/Projection objects during calculations" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        expect(ValueRecord::RowMapper).not_to receive(:new)
        expect(ValueRecord::Projection).not_to receive(:new)
        expect(user_class).not_to receive(:new)

        expect(user_class.count).to eql(5)
        expect(user_class.sum(:id)).to eql(220)
        expect(user_class.minimum(:id)).to eql(42)
        expect(user_class.maximum(:id)).to eql(46)
        expect(user_class.average(:id)).to eq(BigDecimal(44))
        expect(user_class.group(:company_id).count).to eq(1 => 2, 2 => 2, nil => 1)
        expect(user_class.group(:company_id).sum(:lock_version)).to eq(1 => 2, 2 => 1, nil => 0)
      end
    end

    it "short-circuits none and limit(0) with zero SQL for both ungrouped and grouped relations" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)

        queries = adapter.count_queries(include_schema: true) do
          [user_class.none, user_class.limit(0)].each do |empty_rel|
            expect(empty_rel.count).to eql(0)
            expect(empty_rel.count(:email)).to eql(0)
            expect(empty_rel.count { true }).to eql(0)
            expect(empty_rel.sum(:id)).to eql(0)
            expect(empty_rel.minimum(:id)).to be_nil
            expect(empty_rel.maximum(:id)).to be_nil
            expect(empty_rel.average(:id)).to be_nil

            grouped_empty = empty_rel.group(:company_id)
            expect(grouped_empty.count).to eq({}).and be_frozen
            expect(grouped_empty.sum(:id)).to eq({}).and be_frozen
            expect(grouped_empty.minimum(:id)).to eq({}).and be_frozen
            expect(grouped_empty.maximum(:id)).to eq({}).and be_frozen
            expect(grouped_empty.average(:id)).to eq({}).and be_frozen
          end
        end

        expect(queries).to eq(0)

        # Also short-circuits without a configured executor.
        unconfigured = build_model_class(adapter: nil)
        expect(unconfigured.none.count).to eql(0)
        expect(unconfigured.limit(0).group(:company_id).sum(:id)).to eq({}).and be_frozen
        expect { unconfigured.count }.to raise_error(ValueRecord::ConfigurationError)
      end
    end

    it "rejects invalid column arguments with ArgumentError and zero SQL, even on none/limit(0)" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)

        queries = adapter.count_queries(include_schema: true) do
          [user_class.all, user_class.none, user_class.limit(0)].each do |rel|
            expect { rel.sum }.to raise_error(ArgumentError)
            expect { rel.sum(nil) }.to raise_error(ArgumentError)
            expect { rel.minimum(nil) }.to raise_error(ArgumentError)
            expect { rel.maximum(nil) }.to raise_error(ArgumentError)
            expect { rel.average(nil) }.to raise_error(ArgumentError)

            %i[count sum minimum maximum average].each do |op|
              expect { rel.public_send(op, "id; DROP TABLE users") }.to raise_error(ArgumentError)
              expect { rel.public_send(op, "users.id") }.to raise_error(ArgumentError)
              expect { rel.public_send(op, "") }.to raise_error(ArgumentError)
              expect { rel.public_send(op, ValueRecord::Arel.sql("id")) }.to raise_error(ArgumentError)
              expect { rel.public_send(op, ValueRecord::Arel.star) }.to raise_error(ArgumentError)
              expect { rel.public_send(op, 123) }.to raise_error(ArgumentError)
              expect { rel.public_send(op, [:id]) }.to raise_error(ArgumentError)
              expect { rel.public_send(op, {id: 1}) }.to raise_error(ArgumentError)
            end
          end
        end

        expect(queries).to eq(0)
      end
    end
  end

  describe "isolation" do
    it "loads calculations without pg, Rails, Sequel, or Ruby core monkey-patches", :isolation do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record/querying"
        require "value_record/record"
        require "value_record/relation"
        require "value_record/sql_expression"

        user_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          table_name "users"
        end
        rel = user_class.group(:company_id).having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1))
        abort "Relation not frozen" unless rel.frozen?
        abort "none.count failed" unless user_class.none.count == 0
        abort "none.group.sum failed" unless user_class.none.group(:company_id).sum(:id) == {}
        after = snapshot.call

        core_classes.each do |klass|
          added_instance = after[klass][0] - before[klass][0]
          added_singleton = after[klass][1] - before[klass][1]
          unless added_instance.empty? && added_singleton.empty?
            abort "Core class #{klass} patched: instance=#{added_instance.inspect}, singleton=#{added_singleton.inspect}"
          end
        end

        abort "Defined top-level ::ActiveRecord" if defined?(::ActiveRecord)
        abort "Defined top-level ::Arel" if defined?(::Arel)
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
        expect(status).to be_success, stderr
      end
    end
  end
end
