# frozen_string_literal: true

require "bigdecimal"
require "date"
require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/arel"

RSpec.describe "Arel and RangeHandler P1 hardening" do
  before(:context) do
    TestSupport::TestDatabase.ensure_database!
  end

  def with_transaction_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK") unless connection.finished?
    end
  end

  def build_model(adapter, table)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = table
    klass.adapter = adapter
    klass
  end

  describe "1. RangeHandler infinite range bounds with PostgreSQL NaN and NULL" do
    def create_metrics_table!(adapter)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE p1_range_metrics (
          id integer PRIMARY KEY,
          score double precision,
          single real,
          rank integer,
          code text
        )
      SQL
      adapter.execute(<<~SQL)
        INSERT INTO p1_range_metrics (id, score, single, rank, code) VALUES
          (1, NULL, NULL, NULL, NULL),
          (2, '-Infinity', '-Infinity', -10, 'a'),
          (3, 5.0, 5.0, 5, 'b'),
          (4, 15.0, 15.0, 15, 'c'),
          (5, 'Infinity', 'Infinity', 100, 'd'),
          (6, 'NaN', 'NaN', 200, 'e')
      SQL
    end

    it "bounds inclusive +Infinity ranges to exclude NaN and NULL on float8 and float4 columns" do
      with_transaction_adapter do |adapter|
        create_metrics_table!(adapter)
        model = build_model(adapter, "p1_range_metrics")

        # 10.0..Float::INFINITY -> BETWEEN $1 AND $2 (excludes NaN and NULL)
        finite_to_inf = model.where(score: 10.0..Float::INFINITY).order(:id)
        expect(finite_to_inf.compiled_query.sql).to end_with('WHERE "p1_range_metrics"."score" BETWEEN $1 AND $2 ORDER BY "p1_range_metrics"."id" ASC')
        expect(finite_to_inf.compiled_query.binds).to eq(["10.0", "Infinity"])
        expect(finite_to_inf.pluck(:id)).to eq([4, 5])

        # Negated 10.0..Float::INFINITY includes NaN and finite < 10.0 and -Infinity, excludes NULL
        not_finite_to_inf = model.where.not(score: 10.0..Float::INFINITY).order(:id)
        expect(not_finite_to_inf.pluck(:id)).to eq([2, 3, 6])

        # -Float::INFINITY..Float::INFINITY -> BETWEEN $1 AND $2 (excludes both NULL and NaN)
        neg_to_pos_inf = model.where(score: -Float::INFINITY..Float::INFINITY).order(:id)
        expect(neg_to_pos_inf.compiled_query.sql).to end_with('WHERE "p1_range_metrics"."score" BETWEEN $1 AND $2 ORDER BY "p1_range_metrics"."id" ASC')
        expect(neg_to_pos_inf.compiled_query.binds).to eq(["-Infinity", "Infinity"])
        expect(neg_to_pos_inf.pluck(:id)).to eq([2, 3, 4, 5])

        # Negated -Float::INFINITY..Float::INFINITY matches only NaN (excludes NULL)
        expect(model.where.not(score: -Float::INFINITY..Float::INFINITY).order(:id).pluck(:id)).to eq([6])

        # ..Float::INFINITY (nil begin, +Infinity end) -> score <= $1 (excludes NULL and NaN)
        nil_to_inf = model.where(score: ..Float::INFINITY).order(:id)
        expect(nil_to_inf.compiled_query.sql).to end_with('WHERE "p1_range_metrics"."score" <= $1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(nil_to_inf.compiled_query.binds).to eq(["Infinity"])
        expect(nil_to_inf.pluck(:id)).to eq([2, 3, 4, 5])

        # (-Float::INFINITY).. (-Infinity begin, nil end) -> score >= $1 (excludes NULL, open-ended above)
        neg_inf_to_nil = model.where(score: (-Float::INFINITY)..).order(:id)
        expect(neg_inf_to_nil.compiled_query.sql).to end_with('WHERE "p1_range_metrics"."score" >= $1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(neg_inf_to_nil.compiled_query.binds).to eq(["-Infinity"])
        expect(neg_inf_to_nil.pluck(:id)).to eq([2, 3, 4, 5, 6])

        # Exclusive upper +Infinity keeps excluding NaN, NULL, and +Infinity
        expect(model.where(score: 10.0...Float::INFINITY).order(:id).pluck(:id)).to eq([4])
        expect(model.where(score: -Float::INFINITY...Float::INFINITY).order(:id).pluck(:id)).to eq([2, 3, 4])
        expect(model.where(score: -Float::INFINITY..10.0).order(:id).pluck(:id)).to eq([2, 3])

        # float4 (real) behaves identically
        expect(model.where(single: 10.0..Float::INFINITY).order(:id).pluck(:id)).to eq([4, 5])
        expect(model.where(single: -Float::INFINITY..Float::INFINITY).order(:id).pluck(:id)).to eq([2, 3, 4, 5])
        expect(model.where(single: ..Float::INFINITY).order(:id).pluck(:id)).to eq([2, 3, 4, 5])
        expect(model.where(single: (-Float::INFINITY)..).order(:id).pluck(:id)).to eq([2, 3, 4, 5, 6])

        # BigDecimal::INFINITY bounds and unscope(where: :score)
        expect(model.where(score: 10.0..BigDecimal::INFINITY).order(:id).pluck(:id)).to eq([4, 5])
        expect(model.where(score: -BigDecimal::INFINITY..BigDecimal::INFINITY).order(:id).pluck(:id)).to eq([2, 3, 4, 5])
        expect(model.where(score: 10.0..Float::INFINITY).unscope(where: :score).count).to eq(6)

        # Exclusive nil end with -Infinity begin still excludes NULL
        expect(model.where(score: (-Float::INFINITY)...nil).order(:id).pluck(:id)).to eq([2, 3, 4, 5, 6])

        # Bulk delete_all on -Infinity..Infinity leaves NULL and NaN rows untouched
        expect(model.where(score: -Float::INFINITY..Float::INFINITY).delete_all).to eq(4)
        expect(model.order(:id).pluck(:id)).to eq([1, 6])
      end
    end

    it "falls back to open-ended predicates on types that do not support Infinity" do
      with_transaction_adapter do |adapter|
        create_metrics_table!(adapter)
        model = build_model(adapter, "p1_range_metrics")

        int_open = model.where(rank: 10..Float::INFINITY).order(:id)
        expect(int_open.compiled_query.sql).to end_with('WHERE "p1_range_metrics"."rank" >= $1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(int_open.compiled_query.binds).to eq(["10"])
        expect(int_open.pluck(:id)).to eq([4, 5, 6])

        int_all = model.where(rank: -Float::INFINITY..Float::INFINITY).order(:id)
        expect(int_all.compiled_query.sql).to end_with('WHERE 1=1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(int_all.compiled_query.binds).to eq([])
        expect(int_all.pluck(:id)).to eq([1, 2, 3, 4, 5, 6])

        int_neg_open = model.where(rank: (-Float::INFINITY)..).order(:id)
        expect(int_neg_open.compiled_query.sql).to end_with('WHERE 1=1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(int_neg_open.pluck(:id)).to eq([1, 2, 3, 4, 5, 6])

        text_all = model.where(code: -Float::INFINITY..Float::INFINITY).order(:id)
        expect(text_all.compiled_query.sql).to end_with('WHERE 1=1 ORDER BY "p1_range_metrics"."id" ASC')
        expect(text_all.pluck(:id)).to eq([1, 2, 3, 4, 5, 6])
      end
    end
  end

  describe "2. Arel::Visitors::ToSql Symbol function names" do
    it "compiles NamedFunction with Symbol names in ToSql and PostgreSQL visitors" do
      t = ValueRecord::Arel::Table.new(:items)
      fn = ValueRecord::Arel::Nodes::NamedFunction.new(:lower, [t[:code]])
      distinct_fn = ValueRecord::Arel::Nodes::NamedFunction.new(:count, [t[:code]])
      distinct_fn.distinct = true

      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      expect(to_sql.compile(fn)).to eq('lower("items"."code")')
      expect(to_sql.compile(distinct_fn)).to eq('count(DISTINCT "items"."code")')

      pg_compiled = ValueRecord::Arel::Compiler.compile(fn.eq("abc"), bind_casted_literals: true)
      expect(pg_compiled.sql).to eq('lower("items"."code") = $1')
      expect(pg_compiled.binds).to eq(["abc"])

      nested = ValueRecord::Arel::Nodes::NamedFunction.new(
        :upper,
        [ValueRecord::Arel::Nodes::NamedFunction.new(:trim, [t[:code]])]
      )
      expect(to_sql.compile(nested)).to eq('upper(trim("items"."code"))')
    end

    it "executes Relation select, where, group, and order with Symbol NamedFunction on live PostgreSQL" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p1_fn_items (
            id integer PRIMARY KEY,
            code text NOT NULL
          )
        SQL
        adapter.execute("INSERT INTO p1_fn_items (id, code) VALUES (1, 'Bravo'), (2, 'alpha')")
        model = build_model(adapter, "p1_fn_items")
        t = model.arel_table
        lower_code = ValueRecord::Arel::Nodes::NamedFunction.new(:lower, [t[:code]])

        filtered = model.where(lower_code.eq("alpha"))
        expect(filtered.compiled_query.sql).to eq('SELECT "p1_fn_items".* FROM "p1_fn_items" WHERE lower("p1_fn_items"."code") = $1')
        expect(filtered.pluck(:id)).to eq([2])

        ordered = model.order(lower_code.asc)
        expect(ordered.pluck(:id)).to eq([2, 1])

        projected = model.select(lower_code.as(:normalized)).order(:id)
        expect(projected.pluck(lower_code)).to eq(["bravo", "alpha"])
      end
    end
  end

  describe "3. BoundSqlLiteral value-distinct equality and hashing" do
    it "treats NaN binds as equal with consistent hashes while distinguishing wire-distinct values" do
      node_class = ValueRecord::Arel::Nodes::BoundSqlLiteral

      bd_nan_a = node_class.new("score = ?", [BigDecimal("NaN")], nil)
      bd_nan_b = node_class.new("score = ?", [BigDecimal("NaN")], nil)
      expect(bd_nan_a).to eql(bd_nan_b)
      expect(bd_nan_a == bd_nan_b).to be(true)
      expect(bd_nan_a.hash).to eq(bd_nan_b.hash)

      fl_nan_a = node_class.new("score = :v", nil, {v: Float::NAN})
      fl_nan_b = node_class.new("score = :v", nil, {v: Float::NAN})
      expect(fl_nan_a).to eql(fl_nan_b)
      expect(fl_nan_a.hash).to eq(fl_nan_b.hash)
      expect(bd_nan_a).not_to eql(node_class.new("score = ?", [Float::NAN], nil))

      pos_zero = node_class.new("score::text = ?", [0.0], nil)
      neg_zero = node_class.new("score::text = ?", [-0.0], nil)
      expect(pos_zero).not_to eql(neg_zero)
      expect(pos_zero == neg_zero).to be(false)

      bd_pos_zero = node_class.new("score::text = :v", nil, {v: BigDecimal("0.0")})
      bd_neg_zero = node_class.new("score::text = :v", nil, {v: BigDecimal("-0.0")})
      expect(bd_pos_zero).not_to eql(bd_neg_zero)

      date_expr = node_class.new("ts::text = ?", [Date.new(2020, 1, 1)], nil)
      datetime_expr = node_class.new("ts::text = ?", [DateTime.new(2020, 1, 1)], nil)
      expect(date_expr).not_to eql(datetime_expr)
      expect(date_expr == datetime_expr).to be(false)

      named_date = node_class.new("ts::text = :d", nil, {d: Date.new(2020, 1, 1)})
      named_datetime = node_class.new("ts::text = :d", nil, {d: DateTime.new(2020, 1, 1)})
      expect(named_date).not_to eql(named_datetime)

      # Nested arrays and Hash key behavior stay consistent with #eql? and #hash
      expect(node_class.new("a = ANY(?)", [[0.0]], nil)).not_to eql(node_class.new("a = ANY(?)", [[-0.0]], nil))
      expect({bd_nan_a => 1, bd_nan_b => 2}.size).to eq(1)
      expect({pos_zero => 1, neg_zero => 2}.size).to eq(2)
      expect({date_expr => 1, datetime_expr => 2}.size).to eq(2)
    end

    it "preserves Relation#or structural compatibility for NaN and prevents row drops or widening on wire-distinct binds" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p1_eq_items (
            id integer PRIMARY KEY,
            grp text NOT NULL,
            score double precision,
            label text NOT NULL
          )
        SQL
        adapter.execute(<<~SQL)
          INSERT INTO p1_eq_items (id, grp, score, label) VALUES
            (1, 'a', 'NaN', '0.0'),
            (2, 'b', 'NaN', '-0.0'),
            (3, 'c', 1.0, '2020-01-01'),
            (4, 'd', 2.0, '2020-01-01T00:00:00.000000Z')
        SQL
        model = build_model(adapter, "p1_eq_items")

        # Relation#or succeeds when both sides share identical HAVING with BigDecimal("NaN")
        r1 = model.group(:grp).having(ValueRecord::SqlExpression.new("max(score) = ?", BigDecimal("NaN"))).where(grp: "a")
        r2 = model.group(:grp).having(ValueRecord::SqlExpression.new("max(score) = ?", BigDecimal("NaN"))).where(grp: "b")
        combined_nan = r1.or(r2).order(:grp)
        expect(combined_nan.pluck(:grp)).to eq(["a", "b"])

        # Relation#or does NOT collapse 0.0 and -0.0 binds into one branch
        or_zeros = model.where(ValueRecord::SqlExpression.new("label = (?)::text", 0.0))
          .or(model.where(ValueRecord::SqlExpression.new("label = (?)::text", -0.0)))
          .order(:id)
        expect(or_zeros.compiled_query.sql).to include("OR")
        expect(or_zeros.compiled_query.binds.length).to eq(2)
        expect(or_zeros.pluck(:id)).to eq([1, 2])

        # Relation#or does NOT collapse Date vs DateTime binds into one branch
        or_dates = model.where(ValueRecord::SqlExpression.new("label = (?)::text", Date.new(2020, 1, 1)))
          .or(model.where(ValueRecord::SqlExpression.new("label = (?)::text", DateTime.new(2020, 1, 1))))
          .order(:id)
        expect(or_dates.compiled_query.sql).to include("OR")
        expect(or_dates.compiled_query.binds.length).to eq(2)
        expect(or_dates.pluck(:id)).to eq([3, 4])

        # Relation#merge does NOT deduplicate Date vs DateTime predicates and widen delete_all
        merged = model.where(ValueRecord::SqlExpression.new("label = (?)::text", Date.new(2020, 1, 1)))
          .merge(model.where(ValueRecord::SqlExpression.new("label = (?)::text", DateTime.new(2020, 1, 1))))
        expect(merged.compiled_query.binds.length).to eq(2)
        expect(merged.pluck(:id)).to eq([])
        expect(merged.delete_all).to eq(0)
        expect(model.count).to eq(4)
      end
    end
  end

  describe "4. WriteCompiler / ToSql subqueries in write WHERE clauses" do
    it "keeps subquery project, group, order, limit, and SqlLiteral clauses out of binds while still binding subquery values" do
      posts = ValueRecord::Arel::Table.new(:posts)
      users = ValueRecord::Arel::Table.new(:users)

      subquery = users.from
        .project(:id)
        .where(users[:role].eq("banned"))
        .group(:id)
        .having(users[:id].count.gt(0))
        .order(:id)
        .take(10)

      delete_q = ValueRecord::Arel::WriteCompiler.compile_delete(
        table: posts,
        where: posts[:user_id].not_in(subquery)
      )
      expect(delete_q.sql).to eq(
        'DELETE FROM "posts" WHERE "posts"."user_id" NOT IN ' \
        '(SELECT id FROM "users" WHERE "users"."role" = $1 GROUP BY id HAVING COUNT("users"."id") > $2 ORDER BY id LIMIT 10)'
      )
      expect(delete_q.binds).to eq(["banned", 0])

      update_q = ValueRecord::Arel::WriteCompiler.compile_update(
        table: posts,
        assignments: {title: "archived"},
        where: [posts[:published].eq(true), posts[:user_id].in(users.from.project(:id).where(users[:role].eq("guest")))]
      )
      expect(update_q.sql).to eq(
        'UPDATE "posts" SET "title" = $1 WHERE "posts"."published" = $2 AND "posts"."user_id" IN ' \
        '(SELECT id FROM "users" WHERE "users"."role" = $3)'
      )
      expect(update_q.binds).to eq(["archived", true, "guest"])

      exists_q = ValueRecord::Arel::WriteCompiler.compile_delete(
        table: posts,
        where: users.from.project(1).where(users[:id].eq(posts[:user_id]).and(users[:role].eq("spam"))).exists
      )
      expect(exists_q.sql).to eq(
        'DELETE FROM "posts" WHERE EXISTS (SELECT 1 FROM "users" WHERE "users"."id" = "posts"."user_id" AND "users"."role" = $1)'
      )
      expect(exists_q.binds).to eq(["spam"])

      # Outer SqlLiteral in write WHERE stays bound while subquery SqlLiteral clauses remain SQL
      outer_literal = ValueRecord::Arel.sql("now()")
      mixed_q = ValueRecord::Arel::WriteCompiler.compile_update(
        table: posts,
        assignments: {title: "done"},
        where: [posts[:note].eq(outer_literal), posts[:user_id].in(users.from.project(:id).where(users[:role].eq("member")))]
      )
      expect(mixed_q.sql).to eq(
        'UPDATE "posts" SET "title" = $1 WHERE "posts"."note" = $2 AND "posts"."user_id" IN ' \
        '(SELECT id FROM "users" WHERE "users"."role" = $3)'
      )
      expect(mixed_q.binds).to eq(["done", outer_literal, "member"])

      # Scalar subquery via SelectManager and nested subquery-in-subquery
      orgs = ValueRecord::Arel::Table.new(:orgs)
      nested_subquery = users.from.project(:id).where(
        users[:org_id].in(orgs.from.project(:id).where(orgs[:active].eq(true)))
      )
      nested_delete = ValueRecord::Arel::WriteCompiler.compile_delete(
        table: posts,
        where: posts[:user_id].eq(nested_subquery.take(1))
      )
      expect(nested_delete.sql).to eq(
        'DELETE FROM "posts" WHERE "posts"."user_id" = ' \
        '(SELECT id FROM "users" WHERE "users"."org_id" IN (SELECT id FROM "orgs" WHERE "orgs"."active" = $1) LIMIT 1)'
      )
      expect(nested_delete.binds).to eq([true])
    end

    it "executes compile_delete and compile_update with IN, NOT IN, and EXISTS subqueries on live PostgreSQL" do
      with_transaction_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TEMP TABLE p1_users (
            id integer PRIMARY KEY,
            role text NOT NULL
          );
          CREATE TEMP TABLE p1_posts (
            id integer PRIMARY KEY,
            user_id integer NOT NULL,
            status text NOT NULL
          );
          INSERT INTO p1_users (id, role) VALUES
            (1, 'member'),
            (2, 'guest'),
            (3, 'spam');
          INSERT INTO p1_posts (id, user_id, status) VALUES
            (10, 1, 'open'),
            (20, 2, 'open'),
            (30, 3, 'open'),
            (40, 99, 'open');
        SQL

        users = ValueRecord::Arel::Table.new(:p1_users)
        posts = ValueRecord::Arel::Table.new(:p1_posts)

        # UPDATE with IN subquery projecting symbol :id
        update_in = ValueRecord::Arel::WriteCompiler.compile_update(
          table: posts,
          assignments: {status: "flagged"},
          where: posts[:user_id].in(users.from.project(:id).where(users[:role].eq("guest")).group(:id).order(:id)),
          returning: :id
        )
        updated_ids = adapter.execute(update_in.sql, update_in.binds).hashes.map { |r| r["id"] }
        expect(updated_ids).to eq([20])

        # DELETE with EXISTS subquery projecting 1
        delete_exists = ValueRecord::Arel::WriteCompiler.compile_delete(
          table: posts,
          where: users.from.project(1).where(users[:id].eq(posts[:user_id]).and(users[:role].eq("spam"))).exists,
          returning: :id
        )
        exists_deleted_ids = adapter.execute(delete_exists.sql, delete_exists.binds).hashes.map { |r| r["id"] }
        expect(exists_deleted_ids).to eq([30])

        # DELETE with NOT IN subquery projecting symbol :id
        delete_not_in = ValueRecord::Arel::WriteCompiler.compile_delete(
          table: posts,
          where: posts[:user_id].not_in(users.from.project(:id)),
          returning: :id
        )
        not_in_deleted_ids = adapter.execute(delete_not_in.sql, delete_not_in.binds).hashes.map { |r| r["id"] }
        expect(not_in_deleted_ids).to eq([40])

        remaining = adapter.execute("SELECT id, status FROM p1_posts ORDER BY id").hashes
        expect(remaining).to eq([
          {"id" => 10, "status" => "open"},
          {"id" => 20, "status" => "flagged"}
        ])
      end
    end
  end
end
