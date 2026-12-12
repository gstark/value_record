# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation::QueryCombinators do
  def build_model_class(adapter: nil, table: "users", class_name: "User", primary_key: :UNSET)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      define_singleton_method(:name) { class_name }
    end
    klass.table_name = table unless table.nil?
    klass.primary_key = primary_key unless primary_key.equal?(:UNSET)
    klass.adapter = adapter unless adapter.nil?
    klass
  end

  def with_seeded_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter, connection
    end
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  after(:context) { TestSupport::TestDatabase.reset! }

  describe "#or" do
    it "extracts shared predicates outside OR grouping, preserves SQL grouping, and handles multi-chain and where.not" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        left = user_class.where(company_id: 1).where(first_name: "Sam")
        right = user_class.where(company_id: 1).where(first_name: "Alex")
        combined = left.or(right).order(:id)

        expect(combined).to be_frozen
        expect(combined.where_clause).to be_frozen
        expect(combined.where_clause.predicates).to all(be_frozen)
        expect(combined.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."company_id" = $1 AND ("users"."first_name" = $2 OR "users"."first_name" = $3) ORDER BY "users"."id" ASC'
        )
        expect(combined.to_a.map(&:id)).to eq([42, 43])

        # Original relations are completely untouched.
        expect(left.to_a.map(&:id)).to eq([42])
        expect(right.to_a.map(&:id)).to eq([43])

        # Shared predicate with IS NULL in one branch.
        shared_with_null = user_class.where(active: true).where(company_id: 1)
          .or(user_class.where(active: true).where(email: nil))
          .order(:id)
        expect(shared_with_null.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND ("users"."company_id" = $2 OR "users"."email" IS NULL) ORDER BY "users"."id" ASC'
        )
        expect(shared_with_null.to_a.map(&:id)).to eq([42, 43, 45])

        # Multi-chain OR flattens cleanly.
        chained = user_class.where(id: 42)
          .or(user_class.where(id: 44))
          .or(user_class.where(id: 46))
          .order(:id)
        expect(chained.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE ("users"."id" = $1 OR "users"."id" = $2 OR "users"."id" = $3) ORDER BY "users"."id" ASC'
        )
        expect(chained.to_a.map(&:id)).to eq([42, 44, 46])

        # OR combined with where.not.
        with_not = user_class.where(company_id: 1)
          .or(user_class.where.not(active: true))
          .order(:id)
        expect(with_not.to_a.map(&:id)).to eq([42, 43, 44])

        # OR with grouped multi-key where.not.
        with_grouped_not = user_class.where(id: 43)
          .or(user_class.where.not(first_name: "Alex", active: true))
          .order(:id)
        expect(with_grouped_not.to_a.map(&:id)).to eq([42, 43, 44, 45, 46])

        # OR with empty where (all) simplifies to all.
        expect(user_class.all.or(user_class.where(id: 42)).order(:id).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])
        expect(user_class.where(id: 42).or(user_class.all).order(:id).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])

        # Identical predicates simplify without duplication.
        same = user_class.where(id: 42).or(user_class.where(id: 42))
        expect(same.to_sql).to eq('SELECT "users".* FROM "users" WHERE "users"."id" = $1')
        expect(same.to_a.map(&:id)).to eq([42])

        # Multi-predicate branches on both sides preserve SQL grouping when chained with an outer AND.
        multi_branch = user_class.where(company_id: 1, first_name: "Sam")
          .or(user_class.where(company_id: 2, active: false))
          .where(active: true)
          .order(:id)
        expect(multi_branch.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE ("users"."company_id" = $1 AND "users"."first_name" = $2 OR "users"."company_id" = $3 AND "users"."active" = $4) AND "users"."active" = $5 ORDER BY "users"."id" ASC'
        )
        expect(multi_branch.to_a.map(&:id)).to eq([42])
      end
    end

    it "handles none on left, right, or both sides when structurally compatible and checks compatibility first" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        active = user_class.where(active: true).order(:id)
        none_ordered = user_class.none.order(:id)

        left_none = none_ordered.or(active)
        right_none = active.or(none_ordered)
        both_none = none_ordered.or(none_ordered)

        expect(left_none.null_relation?).to be(false)
        expect(right_none.null_relation?).to be(false)
        expect(both_none.null_relation?).to be(true)

        expect(left_none.to_a.map(&:id)).to eq([42, 43, 45, 46])
        expect(right_none.to_a.map(&:id)).to eq([42, 43, 45, 46])

        queries = adapter.count_queries(include_schema: true) do
          expect(both_none.to_a).to eq([]).and be_frozen
        end
        expect(queries).to eq(0)

        # Structural incompatibility is still enforced even when one side is none.
        expect {
          user_class.limit(1).none.or(user_class.where(active: true))
        }.to raise_error(ArgumentError, /structurally compatible.*:limit/i)

        expect {
          user_class.where(active: true).or(user_class.order(:id).none)
        }.to raise_error(ArgumentError, /structurally compatible.*:order/i)

        # Matching structural clauses with none succeeds.
        limited_active = user_class.where(active: true).order(:id).limit(2)
        expect(user_class.order(:id).limit(2).none.or(limited_active).to_a.map(&:id)).to eq([42, 43])
      end
    end

    it "raises ArgumentError for incompatible limit, order, model, table, or non-Relation arguments" do
      user_class = build_model_class(table: "users", class_name: "User")
      other_user_class = build_model_class(table: "users", class_name: "AdminUser")
      post_class = build_model_class(table: "posts", class_name: "Post")

      expect {
        user_class.where(active: true).or(active: false)
      }.to raise_error(ArgumentError, /Hash.*#or.*ValueRecord::Relation/)

      expect {
        user_class.where(active: true).or(nil)
      }.to raise_error(ArgumentError, /NilClass.*#or/)

      expect {
        user_class.where(active: true).or(other_user_class.where(active: false))
      }.to raise_error(ArgumentError, /same model and table/i)

      expect {
        user_class.where(active: true).or(post_class.where(published: true))
      }.to raise_error(ArgumentError, /same model and table/i)

      aliased_table = ValueRecord::Arel::Table.new("users", as: "u2")
      aliased_rel = ValueRecord::Relation.new(user_class, table: aliased_table)
      expect {
        user_class.all.or(aliased_rel)
      }.to raise_error(ArgumentError, /same model and table/i)

      expect {
        user_class.limit(2).or(user_class.where(active: true))
      }.to raise_error(ArgumentError, /structurally compatible.*:limit/)

      expect {
        user_class.order(:id).or(user_class.order(id: :desc))
      }.to raise_error(ArgumentError, /structurally compatible.*:order/)

      expect {
        user_class.order(:id).limit(2).or(user_class.order(id: :desc).limit(3))
      }.to raise_error(ArgumentError, /structurally compatible.*\[:limit, :order\]/)

      # Matching order and limit are compatible.
      compatible = user_class.where(active: true).order(:id).limit(2)
        .or(user_class.where(email: nil).order(:id).limit(2))
      expect(compatible.order_values).to eq([user_class.arel_table[:id].asc])
      expect(compatible.limit_value).to eq(2)
    end
  end

  describe "#and" do
    it "combines predicates immutably, preserves matching structural clauses, and propagates none" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        first_two = user_class.where(id: [42, 43]).order(:id)
        middle_two = user_class.where(id: [43, 44]).order(:id)
        combined = first_two.and(middle_two)

        expect(combined).to be_frozen
        expect(combined.where_clause).to be_frozen
        expect(combined.where_clause.predicates).to all(be_frozen)
        expect(combined.to_a.map(&:id)).to eq([43])

        # Neither operand was mutated.
        expect(first_two.to_a.map(&:id)).to eq([42, 43])
        expect(middle_two.to_a.map(&:id)).to eq([43, 44])

        # Propagates none from either side with 0 queries.
        left_none = user_class.none.order(:id).and(first_two)
        right_none = first_two.and(user_class.none.order(:id))

        expect(left_none.null_relation?).to be(true)
        expect(right_none.null_relation?).to be(true)

        queries = adapter.count_queries(include_schema: true) do
          expect(left_none.to_a).to eq([]).and be_frozen
          expect(right_none.to_a).to eq([]).and be_frozen
        end
        expect(queries).to eq(0)
      end
    end

    it "raises ArgumentError for non-Relation, mismatched model/table, or structural incompatibility" do
      user_class = build_model_class(table: "users", class_name: "User")
      post_class = build_model_class(table: "posts", class_name: "Post")

      expect {
        user_class.all.and(id: 42)
      }.to raise_error(ArgumentError, /Hash.*#and.*ValueRecord::Relation/)

      expect {
        user_class.all.and(post_class.all)
      }.to raise_error(ArgumentError, /same model and table/i)

      expect {
        user_class.limit(2).and(user_class.where(active: true))
      }.to raise_error(ArgumentError, /structurally compatible.*:limit/)

      expect {
        user_class.order(:id).and(user_class.order(id: :desc))
      }.to raise_error(ArgumentError, /structurally compatible.*:order/)

      expect {
        user_class.limit(2).none.and(user_class.where(active: true))
      }.to raise_error(ArgumentError, /structurally compatible.*:limit/)
    end
  end

  describe "#merge" do
    it "replaces conflicting single-column predicates, appends order, overrides non-nil limit, and stays immutable" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        # Replacing IN, Range, OR, and equality predicates on the same column (matching Rails merging_test.rb).
        sam_and_alex = user_class.where(id: [42, 43]).order(:id)
        alex_and_inactive = user_class.where(id: [43, 44]).order(:id)

        expect(sam_and_alex.merge(user_class.where(id: 43)).to_a.map(&:id)).to eq([43])
        expect(sam_and_alex.merge(user_class.where(id: 44)).to_a.map(&:id)).to eq([44])
        expect(sam_and_alex.merge(alex_and_inactive).to_a.map(&:id)).to eq([43, 44])
        expect(alex_and_inactive.merge(sam_and_alex).to_a.map(&:id)).to eq([42, 43])

        ranged = user_class.where(id: 42..43).order(:id)
        expect(ranged.merge(user_class.where(id: 44)).to_a.map(&:id)).to eq([44])

        ored = user_class.where(id: 42).or(user_class.where(id: 43)).order(:id)
        expect(ored.merge(user_class.where(id: 44)).to_a.map(&:id)).to eq([44])

        # Multi-column OR on RHS does not strip LHS id predicate (intersection).
        sam_or_patel = user_class.where(id: 42).or(user_class.where(last_name: "Patel"))
        expect(sam_and_alex.merge(sam_or_patel).to_a.map(&:id)).to eq([42])

        # Collapses matching LHS column predicates while keeping all RHS predicates and unrelated LHS predicates.
        left = user_class.where(first_name: "Sam").where(active: true)
        right = user_class.where(first_name: "Alex").where(company_id: 1)
        merged = left.merge(right)

        expect(merged).to be_frozen
        expect(merged.where_clause).to be_frozen
        expect(merged.where_clause.predicates).to all(be_frozen)
        expect(merged.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."first_name" = $2 AND "users"."company_id" = $3'
        )
        expect(merged.to_a.map(&:id)).to eq([43])

        # Collapses LHS only, preserving multiple RHS predicates on the same column.
        multi_rhs = user_class.where(first_name: "Sam").where(active: true)
          .merge(user_class.where(first_name: "Alex").where(first_name: "Jo"))
        expect(multi_rhs.compiled_query.binds).to eq(["t", "Alex", "Jo"])
        expect(multi_rhs.to_a).to eq([])

        # Merging where.not replaces matching LHS column equality (Rails merging_test.rb).
        expect(user_class.where(id: 42).merge(user_class.where.not(id: [43, 44])).order(:id).to_a.map(&:id))
          .to eq([42, 45, 46])

        # Merging with Arel predicates replaces matching column predicate.
        lock_col = user_class.arel_table[:lock_version]
        expect(user_class.where(lock_col.eq(0)).merge(user_class.where(lock_col.gt(0))).order(:id).to_a.map(&:id))
          .to eq([43, 45])

        # Identical predicates are not duplicated when merging self.
        not_inactive = user_class.where.not(id: [44, 45])
        expect(not_inactive.merge(not_inactive).to_sql).to eq(not_inactive.to_sql)

        # Order appends RHS after LHS in merge order.
        ordered = user_class.order(active: :desc).merge(user_class.order(id: :asc))
        expect(ordered.to_sql).to eq(
          'SELECT "users".* FROM "users" ORDER BY "users"."active" DESC, "users"."id" ASC'
        )
        expect(ordered.to_a.map(&:id)).to eq([42, 43, 45, 46, 44])

        # Empty RHS order preserves LHS order.
        expect(user_class.order(id: :desc).merge(user_class.where(active: true)).to_a.map(&:id))
          .to eq([46, 45, 43, 42])

        # Limit overrides when RHS limit is non-nil (including 0) and preserves LHS limit when RHS limit is nil.
        expect(user_class.order(:id).limit(2).merge(user_class.where(active: true)).limit_value).to eq(2)
        expect(user_class.order(:id).limit(2).merge(user_class.limit(4)).limit_value).to eq(4)
        expect(user_class.order(:id).limit(2).merge(user_class.limit(0)).limit_value).to eq(0)
        expect(user_class.order(:id).limit(2).merge(user_class.limit(0)).to_a).to eq([])

        # Neither left nor right was mutated.
        expect(left.to_a.map(&:id)).to eq([42])
        expect(right.to_a.map(&:id)).to eq([43])
      end
    end

    it "propagates none from either operand and rejects non-Relation or mismatched model/table" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        post_class = build_model_class(adapter: adapter, table: "posts", class_name: "Post")
        user_class.table_metadata

        left_none = user_class.none.merge(user_class.where(active: true).order(:id).limit(2))
        right_none = user_class.where(active: true).order(:id).limit(2).merge(user_class.none)

        expect(left_none.null_relation?).to be(true)
        expect(right_none.null_relation?).to be(true)

        queries = adapter.count_queries(include_schema: true) do
          expect(left_none.to_a).to eq([]).and be_frozen
          expect(right_none.to_a).to eq([]).and be_frozen
        end
        expect(queries).to eq(0)

        expect { user_class.all.merge(active: true) }.to raise_error(ArgumentError, /Hash.*#merge/)
        expect { user_class.all.merge(nil) }.to raise_error(ArgumentError, /NilClass.*#merge/)
        expect { user_class.all.merge(post_class.all) }.to raise_error(ArgumentError, /same model and table/i)
      end
    end
  end

  describe "#rewhere, #unscope, and #except" do
    it "replaces matching column predicates with #rewhere while preserving other clauses and null_relation" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        base = user_class.where(first_name: "Alex", active: true).order(:id).limit(5)
        replaced = base.rewhere(active: false)

        expect(replaced).to be_frozen
        expect(replaced.order_values).to eq([user_class.arel_table[:id].asc])
        expect(replaced.limit_value).to eq(5)
        expect(replaced.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."first_name" = $1 AND "users"."active" = $2 ORDER BY "users"."id" ASC LIMIT 5'
        )
        expect(replaced.to_a.map(&:id)).to eq([44])
        expect(base.to_a.map(&:id)).to eq([43])

        # Works on root relation and accepts Hash positional arg or multiple columns.
        expect(user_class.all.rewhere("email" => nil).to_a.map(&:id)).to eq([45])
        expect(
          user_class.where(company_id: 1, active: false).rewhere(company_id: 2, active: true).to_a.map(&:id)
        ).to eq([45])

        # Replaces where.not, IN, and Range predicates on the same column.
        expect(user_class.where.not(id: 42).rewhere(id: 42).to_a.map(&:id)).to eq([42])
        expect(user_class.where(id: [42, 43]).rewhere(id: 44).to_a.map(&:id)).to eq([44])
        expect(user_class.where(id: 42..43).rewhere(id: 46).to_a.map(&:id)).to eq([46])

        # Rejects empty/no-arg and non-Hash arguments.
        expect { base.rewhere }.to raise_error(ArgumentError)
        expect { base.rewhere({}) }.to raise_error(ArgumentError)
        expect { base.rewhere(nil) }.to raise_error(ArgumentError)
        expect { base.rewhere("active = false") }.to raise_error(ArgumentError)
        expect { base.rewhere(user_class.arel_table[:active].eq(false)) }.to raise_error(ArgumentError)
        expect { base.rewhere(123) }.to raise_error(ArgumentError)
      end
    end

    it "removes targeted clauses and column-level where predicates with #unscope and validates arguments" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        scoped = user_class.where(company_id: 1, active: true).where.not(email: nil).order(id: :desc).limit(1)
        expect(scoped.to_a.map(&:id)).to eq([43])

        # Single-column where unscope.
        without_company = scoped.unscope(where: :company_id).unscope(:limit)
        expect(without_company.to_a.map(&:id)).to eq([46, 43, 42])

        # Multi-column where unscope.
        without_company_and_email = scoped.unscope(where: [:company_id, :email]).unscope(:order, :limit).order(:id)
        expect(without_company_and_email.to_a.map(&:id)).to eq([42, 43, 45, 46])

        # Table-qualified where unscope (dotted string and nested hash).
        expect(
          user_class.where(company_id: 1, active: true).unscope(where: "users.company_id").order(:id).to_a.map(&:id)
        ).to eq([42, 43, 45, 46])
        expect(
          user_class.where(company_id: 1, active: true).unscope(where: {users: :company_id}).order(:id).to_a.map(&:id)
        ).to eq([42, 43, 45, 46])

        # Unscoping a column not present in where leaves predicates intact; works on range and grouped array+nil.
        expect(user_class.where(id: 42).unscope(where: :unknown_column).to_a.map(&:id)).to eq([42])
        expect(user_class.where(id: 42..43).unscope(where: :id).order(:id).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])
        expect(user_class.where(email: ["sam@example.com", nil]).unscope(where: :email).order(:id).to_a.map(&:id))
          .to eq([42, 43, 44, 45, 46])

        # Full clause unscoping (:where, :order, :limit).
        unscoped_where = scoped.unscope(:where)
        expect(unscoped_where.where_clause).to eq(ValueRecord::Relation::WhereClause.empty)
        expect(unscoped_where.order_values).to eq(scoped.order_values)
        expect(unscoped_where.limit_value).to eq(1)
        expect(unscoped_where.to_a.map(&:id)).to eq([46])

        unscoped_all = scoped.unscope(:where, :order, :limit)
        expect(unscoped_all.where_clause).to eq(ValueRecord::Relation::WhereClause.empty)
        expect(unscoped_all.order_values).to eq([])
        expect(unscoped_all.limit_value).to be_nil
        expect(unscoped_all.order(:id).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])

        # Unscoping order enables #or compatibility with an unordered relation.
        or_after_unscope = user_class.order(:id).where(id: 42).unscope(:order)
          .or(user_class.where(id: 43))
          .order(:id)
        expect(or_after_unscope.to_a.map(&:id)).to eq([42, 43])

        # Original scoped relation is unchanged.
        expect(scoped.to_a.map(&:id)).to eq([43])

        # Invalid arguments raise ArgumentError.
        expect { scoped.unscope }.to raise_error(ArgumentError)
        expect { scoped.unscope({}) }.to raise_error(ArgumentError)
        expect { scoped.unscope(:bogus) }.to raise_error(ArgumentError)
        expect { scoped.unscope("where") }.to raise_error(ArgumentError)
        expect { scoped.unscope(order: :id) }.to raise_error(ArgumentError)
        expect { scoped.unscope(limit: 1) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: []) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: nil) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: "") }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: 123) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: {}) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: {users: []}) }.to raise_error(ArgumentError)
        expect { scoped.unscope(where: {users: ""}) }.to raise_error(ArgumentError)
      end
    end

    it "resets listed clauses with #except and rejects unknown or non-symbol clauses" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        scoped = user_class.where(active: true).order(id: :desc).limit(1)
        expect(scoped.to_a.map(&:id)).to eq([46])

        no_order_or_limit = scoped.except(:order, :limit)
        expect(no_order_or_limit).to be_frozen
        expect(no_order_or_limit.where_clause).to eq(scoped.where_clause)
        expect(no_order_or_limit.order_values).to eq([])
        expect(no_order_or_limit.limit_value).to be_nil
        expect(no_order_or_limit.order(:id).to_a.map(&:id)).to eq([42, 43, 45, 46])

        cleared = scoped.except(:where, :order, :limit)
        expect(cleared).to eq(user_class.all)
        expect(scoped.except).to equal(scoped)

        expect { scoped.except(:bogus) }.to raise_error(ArgumentError)
        expect { scoped.except("where") }.to raise_error(ArgumentError)
        expect { scoped.except(where: :active) }.to raise_error(ArgumentError)
        expect { scoped.except(nil) }.to raise_error(ArgumentError)
      end
    end
  end

  describe "#none and null_relation safety" do
    it "executes zero SQL queries for all read and finder methods, emits empty #to_sql, and never broadens" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        post_class = build_model_class(adapter: adapter, table: "posts", class_name: "Post")

        # Cold model: none.to_a and none.each execute 0 queries total (including schema).
        cold_queries = adapter.count_queries(include_schema: true) do
          expect(user_class.none).to be_frozen
          expect(user_class.none.null_relation?).to be(true)
          expect(user_class.all.none).to eq(user_class.none)
          expect(user_class.none).not_to eq(user_class.all)
          expect(user_class.none.to_sql).to eq("").and be_frozen
          expect(user_class.none.to_a).to eq([]).and be_frozen
          yielded = []
          expect(user_class.none.each { |u| yielded << u }).to eq(user_class.none)
          expect(yielded).to eq([])
          expect(user_class.none.each.to_a).to eq([])
        end
        expect(cold_queries).to eq(0)

        # Warm schema cache: ALL finder and read methods run 0 queries total.
        user_class.table_metadata
        none_rel = user_class.none

        warm_capture = adapter.capture_queries(include_schema: true) do
          expect(none_rel.to_a).to eq([]).and be_frozen
          expect(none_rel.each.to_a).to eq([])
          expect(none_rel.first).to be_nil
          expect(none_rel.first(2)).to eq([]).and be_frozen
          expect(none_rel.find_by(email: "sam@example.com")).to be_nil
          expect { none_rel.find(42) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.primary_key).to eq(:id)
            expect(error.id).to eq(42)
          end
          expect { none_rel.find_by!(email: "sam@example.com") }.to raise_error(ValueRecord::RecordNotFound)
          expect { none_rel.first! }.to raise_error(ValueRecord::RecordNotFound)
        end
        expect(warm_capture.schema_events).to be_empty
        expect(warm_capture.application_events).to be_empty

        # none cannot be broadened by where, where.not, order, limit, rewhere, unscope, except, merge, or and.
        broadening_attempts = [
          none_rel.where(active: true),
          none_rel.where.not(active: false),
          none_rel.order(:id),
          none_rel.limit(10),
          none_rel.where(active: true).rewhere(active: false),
          none_rel.where(active: true).unscope(:where),
          none_rel.where(active: true).unscope(where: :active),
          none_rel.where(active: true).order(:id).limit(5).except(:where, :order, :limit),
          none_rel.merge(user_class.where(active: true)),
          user_class.where(active: true).merge(none_rel),
          none_rel.and(user_class.where(active: true)),
          user_class.where(active: true).and(none_rel)
        ]

        attempt_queries = adapter.count_queries(include_schema: true) do
          broadening_attempts.each do |rel|
            expect(rel.null_relation?).to be(true), "expected #{rel.inspect} to remain null_relation"
            expect(rel.to_sql).to eq("")
            expect(rel.to_a).to eq([]).and be_frozen
          end
        end
        expect(attempt_queries).to eq(0)

        # Executor safety: direct Executor#call returns [] with 0 queries, and build_select_manager emits WHERE 1=0.
        executor_queries = adapter.count_queries(include_schema: true) do
          expect(user_class.query_executor.call(none_rel)).to eq([]).and be_frozen
          expect(user_class.query_executor.to_sql(none_rel)).to eq("").and be_frozen
          expect(ValueRecord::Relation::Executor.to_sql(none_rel)).to eq("").and be_frozen
        end
        expect(executor_queries).to eq(0)

        compiled_none = ValueRecord::Relation::Executor.compile(none_rel)
        expect(compiled_none.sql).to eq('SELECT "users".* FROM "users" WHERE 1=0')
        expect(compiled_none.binds).to eq([])

        # Subquery safety against live PostgreSQL 17: Post.where(user_id: User.none) must return [] (never all posts!).
        expect(post_class.all.to_a.size).to eq(4)
        subquery_rel = post_class.where(user_id: user_class.none)
        expect(subquery_rel.to_sql).to eq(
          'SELECT "posts".* FROM "posts" WHERE "posts"."user_id" IN (SELECT "users"."id" FROM "users" WHERE 1=0)'
        )
        expect(subquery_rel.to_a).to eq([]).and be_frozen

        # Even if chained with where/rewhere/unscope, subquery still emits WHERE 1=0 and returns [].
        chained_none_subquery = post_class.where(user_id: user_class.none.where(active: true).unscope(:where))
        expect(chained_none_subquery.to_a).to eq([])
      end
    end

    it "works cleanly without a configured executor" do
      user_class = build_model_class(adapter: nil, table: "users", class_name: "User")
      none_rel = user_class.none

      expect(none_rel.to_sql).to eq("").and be_frozen
      expect(none_rel.inspect).to include("none=true")
      expect(none_rel.to_a).to eq([]).and be_frozen
      expect(none_rel.each.to_a).to eq([])
      expect(none_rel.first).to be_nil
      expect(none_rel.first(3)).to eq([]).and be_frozen
      expect(none_rel.find_by(email: "sam@example.com")).to be_nil
      expect { none_rel.find(42) }.to raise_error(ValueRecord::RecordNotFound)
      expect { none_rel.find_by!(email: "sam@example.com") }.to raise_error(ValueRecord::RecordNotFound)
      expect { none_rel.first! }.to raise_error(ValueRecord::RecordNotFound)

      default_state = ValueRecord::Relation::QueryState.new(
        where_clause: ValueRecord::Relation::WhereClause.empty,
        order_values: [],
        limit_value: nil
      )
      expect(default_state.null_relation).to be(false)
      expect {
        ValueRecord::Relation::QueryState.new(
          where_clause: ValueRecord::Relation::WhereClause.empty,
          order_values: [],
          limit_value: nil,
          null_relation: "yes"
        )
      }.to raise_error(ArgumentError, /null_relation/)
    end
  end

  describe "isolation" do
    it "loads value_record with QueryCombinators without pg, Rails, ActiveRecord, ActiveSupport, or Sequel", :isolation do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record"

        user_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          table_name "users"
        end

        combined = user_class.where(active: true)
          .or(user_class.where(email: nil))
          .and(user_class.where(company_id: 1))
          .merge(user_class.limit(2))
          .rewhere(active: false)
          .unscope(:limit)
          .except(:where)
        none_rel = user_class.none

        abort "Missing QueryCombinators" unless defined?(ValueRecord::Relation::QueryCombinators)
        abort "Combined relation not frozen" unless combined.frozen?
        abort "None relation not empty" unless none_rel.to_a == [] && none_rel.to_sql == ""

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
