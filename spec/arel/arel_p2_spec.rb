# frozen_string_literal: true

require "date"
require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/arel"

RSpec.describe "Arel P2 hardening fixes" do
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

  describe "1. Empty Arel predicate groups (grouping_any / grouping_all)" do
    it "compiles empty *_any([]) predicates to 1=0 and empty *_all([]) predicates to 1=1" do
      items = ValueRecord::Arel::Table.new(:items)
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

      any_predicates = [
        items[:score].eq_any([]),
        items[:score].not_eq_any([]),
        items[:score].in_any([]),
        items[:score].not_in_any([]),
        items[:score].gt_any([]),
        items[:score].gteq_any([]),
        items[:score].lt_any([]),
        items[:score].lteq_any([]),
        items[:name].matches_any([]),
        items[:name].does_not_match_any([])
      ]

      any_predicates.each do |predicate|
        expect(to_sql.compile(predicate)).to eq("1=0")
        expect(ValueRecord::Arel::Compiler.compile(predicate).sql).to eq("1=0")
        expect(ValueRecord::Arel::Compiler.compile(predicate).binds).to eq([])
      end

      all_predicates = [
        items[:score].eq_all([]),
        items[:score].not_eq_all([]),
        items[:score].in_all([]),
        items[:score].not_in_all([]),
        items[:score].gt_all([]),
        items[:score].gteq_all([]),
        items[:score].lt_all([]),
        items[:score].lteq_all([]),
        items[:name].matches_all([]),
        items[:name].does_not_match_all([])
      ]

      all_predicates.each do |predicate|
        expect(to_sql.compile(predicate)).to eq("1=1")
        expect(ValueRecord::Arel::Compiler.compile(predicate).sql).to eq("1=1")
        expect(ValueRecord::Arel::Compiler.compile(predicate).binds).to eq([])
      end

      # Non-empty groups continue to compile normally.
      expect(to_sql.compile(items[:score].eq_any([1, 2]))).to eq('("items"."score" = 1 OR "items"."score" = 2)')
      expect(to_sql.compile(items[:score].eq_all([1, 2]))).to eq('("items"."score" = 1 AND "items"."score" = 2)')
    end

    it "executes empty *_any([]) and *_all([]) Relation predicates cleanly on PostgreSQL 17" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p2_pred_items (
            id integer PRIMARY KEY,
            score integer,
            name text
          )
        SQL
        adapter.execute(<<~SQL)
          INSERT INTO p2_pred_items (id, score, name) VALUES
            (1, 10, 'alpha'),
            (2, 20, 'beta'),
            (3, NULL, NULL)
        SQL

        model = build_model(adapter, "p2_pred_items")
        t = model.arel_table

        [
          t[:score].eq_any([]),
          t[:score].not_eq_any([]),
          t[:score].in_any([]),
          t[:score].gt_any([]),
          t[:name].matches_any([])
        ].each do |pred|
          rel = model.where(pred).order(:id)
          expect(rel.to_sql).to eq('SELECT "p2_pred_items".* FROM "p2_pred_items" WHERE 1=0 ORDER BY "p2_pred_items"."id" ASC')
          expect(rel.pluck(:id)).to eq([])
        end

        [
          t[:score].eq_all([]),
          t[:score].not_eq_all([]),
          t[:score].in_all([]),
          t[:score].gt_all([]),
          t[:name].matches_all([])
        ].each do |pred|
          rel = model.where(pred).order(:id)
          expect(rel.to_sql).to eq('SELECT "p2_pred_items".* FROM "p2_pred_items" WHERE 1=1 ORDER BY "p2_pred_items"."id" ASC')
          expect(rel.pluck(:id)).to eq([1, 2, 3])
        end

        # Combining with another predicate, inverting with where.not, unscoping, and tautology guard.
        expect(model.where(t[:score].eq_any([])).or(model.where(id: 2)).order(:id).pluck(:id)).to eq([2])
        expect(model.where.not(t[:score].eq_any([])).order(:id).pluck(:id)).to eq([1, 2, 3])
        expect(model.where.not(t[:score].eq_all([])).order(:id).pluck(:id)).to eq([])
        expect(model.where(t[:score].eq_any([])).unscope(where: :score).order(:id).pluck(:id)).to eq([1, 2, 3])
        expect { model.where(t[:score].eq_all([])).delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
      end
    end
  end

  describe "2. Quoting literal '*' column names in WriteCompiler" do
    it "quotes '*' columns in INSERT, UPDATE, hash WHERE, and explicit RETURNING lists while preserving wildcard returning" do
      items = ValueRecord::Arel::Table.new(:items)

      insert_q = ValueRecord::Arel::WriteCompiler.compile_insert(
        table: :items,
        values: {"*" => "star_val", :name => "n"},
        returning: ["*"]
      )
      expect(insert_q.sql).to eq('INSERT INTO "items" ("*", "name") VALUES ($1, $2) RETURNING "*"')
      expect(insert_q.binds).to eq(["star_val", "n"])

      insert_sym_q = ValueRecord::Arel::WriteCompiler.compile_insert(
        table: :items,
        values: {:* => "star_val"},
        returning: [:id, :*]
      )
      expect(insert_sym_q.sql).to eq('INSERT INTO "items" ("*") VALUES ($1) RETURNING "id", "*"')

      update_q = ValueRecord::Arel::WriteCompiler.compile_update(
        table: :items,
        assignments: {"*" => "new_val"},
        where: {"*" => "old_val", :note => nil},
        returning: [:id, "*"]
      )
      expect(update_q.sql).to eq(
        'UPDATE "items" SET "*" = $1 WHERE "items"."*" = $2 AND "items"."note" IS NULL RETURNING "id", "*"'
      )
      expect(update_q.binds).to eq(["new_val", "old_val"])

      update_nil_star = ValueRecord::Arel::WriteCompiler.compile_update(
        table: :items,
        assignments: {name: "filled"},
        where: {"*" => nil}
      )
      expect(update_nil_star.sql).to eq('UPDATE "items" SET "name" = $1 WHERE "items"."*" IS NULL')

      delete_q = ValueRecord::Arel::WriteCompiler.compile_delete(
        table: :items,
        where: {"*" => "old_val"},
        returning: [items["*"]]
      )
      expect(delete_q.sql).to eq('DELETE FROM "items" WHERE "items"."*" = $1 RETURNING "*"')
      expect(delete_q.binds).to eq(["old_val"])

      # Wildcard returning modes remain unquoted RETURNING *.
      [:*, "*", true, ValueRecord::Arel.star, [ValueRecord::Arel.star]].each do |mode|
        q = ValueRecord::Arel::WriteCompiler.compile_insert(table: :items, values: {"*" => "v"}, returning: mode)
        expect(q.sql).to eq('INSERT INTO "items" ("*") VALUES ($1) RETURNING *')
      end

      # Non-direct Arel manager path (predicate WHERE) behaves identically.
      pred_update = ValueRecord::Arel::WriteCompiler.compile_update(
        table: items,
        assignments: {"*" => "updated"},
        where: items["*"].eq("initial"),
        returning: ["*"]
      )
      expect(pred_update.sql).to eq('UPDATE "items" SET "*" = $1 WHERE "items"."*" = $2 RETURNING "*"')
      expect(pred_update.binds).to eq(["updated", "initial"])

      pred_wildcard = ValueRecord::Arel::WriteCompiler.compile_delete(
        table: items,
        where: items["*"].eq("updated"),
        returning: true
      )
      expect(pred_wildcard.sql).to eq('DELETE FROM "items" WHERE "items"."*" = $1 RETURNING *')
    end

    it "executes INSERT, UPDATE, and DELETE on a PostgreSQL 17 table with a literal '*' column" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p2_star_cols (
            id integer PRIMARY KEY,
            "*" text,
            label text
          )
        SQL

        ins = ValueRecord::Arel::WriteCompiler.compile_insert(
          table: :p2_star_cols,
          values: {:id => 1, "*" => "alpha", :label => "first"},
          returning: ["*"]
        )
        expect(adapter.execute(ins.sql, ins.binds).hashes).to eq([{"*" => "alpha"}])

        upd = ValueRecord::Arel::WriteCompiler.compile_update(
          table: :p2_star_cols,
          assignments: {"*" => "beta"},
          where: {"*" => "alpha"},
          returning: :*
        )
        expect(adapter.execute(upd.sql, upd.binds).hashes).to eq([{"id" => 1, "*" => "beta", "label" => "first"}])

        upd_true = ValueRecord::Arel::WriteCompiler.compile_update(
          table: :p2_star_cols,
          assignments: {label: "second"},
          where: {id: 1},
          returning: true
        )
        expect(adapter.execute(upd_true.sql, upd_true.binds).hashes).to eq([{"id" => 1, "*" => "beta", "label" => "second"}])

        del = ValueRecord::Arel::WriteCompiler.compile_delete(
          table: :p2_star_cols,
          where: {"*" => "beta"},
          returning: [:id, "*"]
        )
        expect(adapter.execute(del.sql, del.binds).hashes).to eq([{"id" => 1, "*" => "beta"}])
      end
    end
  end

  describe "3. Splitting schema-qualified Symbol table names in Quoter#quote_table_name" do
    it "quotes schema-qualified Symbol table names identically to String table names" do
      quoter = ValueRecord::Arel::Quoter.new

      expect(quoter.quote_table_name(:"app.users")).to eq('"app"."users"')
      expect(quoter.quote_table_name(:"app.users")).to eq(quoter.quote_table_name("app.users"))
      expect(quoter.quote_table_name(:'audit.weird"table')).to eq('"audit"."weird""table"')
      expect(quoter.quote_table_name(:users)).to eq('"users"')
      expect { quoter.quote_table_name(:"app.users\x00evil") }.to raise_error(ArgumentError, /null bytes/i)
    end

    it "executes schema-qualified Symbol table queries and writes on PostgreSQL 17" do
      with_transaction_adapter do |adapter|
        adapter.execute("CREATE SCHEMA p2_sym_schema")
        adapter.execute("CREATE TABLE p2_sym_schema.items (id integer PRIMARY KEY, name text NOT NULL)")

        ins = ValueRecord::Arel::WriteCompiler.compile_insert(
          table: :"p2_sym_schema.items",
          values: {id: 1, name: "widget"},
          returning: :id
        )
        expect(ins.sql).to eq('INSERT INTO "p2_sym_schema"."items" ("id", "name") VALUES ($1, $2) RETURNING "id"')
        expect(adapter.execute(ins.sql, ins.binds).hashes).to eq([{"id" => 1}])

        t = ValueRecord::Arel::Table.new(:"p2_sym_schema.items")
        compiled = ValueRecord::Arel::Compiler.compile(t.from.project(t[:id], t[:name]))
        expect(compiled.sql).to eq('SELECT "p2_sym_schema"."items"."id", "p2_sym_schema"."items"."name" FROM "p2_sym_schema"."items"')
        expect(adapter.execute(compiled.sql, compiled.binds).hashes).to eq([{"id" => 1, "name" => "widget"}])
      end
    end
  end

  describe "4. Fractional seconds in Quoter#quote for Time and DateTime" do
    it "formats UTC Time, offset Time, and DateTime with microsecond precision while keeping Date unchanged" do
      quoter = ValueRecord::Arel::Quoter.new
      utc_time = Time.utc(2025, 3, 15, 10, 20, 30, 123_456)
      offset_time = Time.new(2025, 3, 15, 12, 20, Rational(30_654_321, 1_000_000), "+02:00")
      date_time = DateTime.new(2025, 3, 15, 12, 20, Rational(30_123_456, 1_000_000), "+02:00")
      plain_date = Date.new(2025, 3, 15)

      expect(quoter.quote(utc_time)).to eq("'2025-03-15T10:20:30.123456Z'")
      expect(quoter.quote(offset_time)).to eq("'2025-03-15T10:20:30.654321Z'")
      expect(quoter.quote(date_time)).to eq("'2025-03-15T10:20:30.123456Z'")
      expect(quoter.quote(plain_date)).to eq("'2025-03-15'")

      t = ValueRecord::Arel::Table.new(:events)
      compiled = ValueRecord::Arel::Compiler.compile(
        t.from.project(t[:id]).where(t[:occurred_at].eq(utc_time)),
        bind_casted_literals: false
      )
      expect(compiled.sql).to eq('SELECT "events"."id" FROM "events" WHERE "events"."occurred_at" = \'2025-03-15T10:20:30.123456Z\'')
      expect(compiled.binds).to eq([])
    end

    it "distinguishes microsecond-apart timestamptz rows with inline Time and DateTime literals on PostgreSQL 17" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p2_time_events (
            id integer PRIMARY KEY,
            occurred_at timestamptz NOT NULL
          )
        SQL
        adapter.execute(<<~SQL)
          INSERT INTO p2_time_events (id, occurred_at) VALUES
            (1, '2025-03-15T10:20:30.000000Z'),
            (2, '2025-03-15T10:20:30.123456Z'),
            (3, '2025-03-15T10:20:30.123457Z')
        SQL

        t = ValueRecord::Arel::Table.new(:p2_time_events)
        target_time = Time.utc(2025, 3, 15, 10, 20, 30, 123_456)
        compiled_time = ValueRecord::Arel::Compiler.compile(
          t.from.project(t[:id]).where(t[:occurred_at].eq(target_time)),
          bind_casted_literals: false
        )
        expect(adapter.execute(compiled_time.sql, compiled_time.binds).hashes).to eq([{"id" => 2}])

        target_dt = DateTime.new(2025, 3, 15, 12, 20, Rational(30_123_457, 1_000_000), "+02:00")
        compiled_dt = ValueRecord::Arel::Compiler.compile(
          t.from.project(t[:id]).where(t[:occurred_at].eq(target_dt)),
          bind_casted_literals: false
        )
        expect(adapter.execute(compiled_dt.sql, compiled_dt.binds).hashes).to eq([{"id" => 3}])
      end
    end
  end

  describe "5. Deep-cloning Array operands in Nodes::Binary#initialize_copy" do
    it "isolates IN, NOT IN, Binary array elements, and cloned SelectManager predicates from mutation" do
      items = ValueRecord::Arel::Table.new(:items)
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

      quoted_val = ValueRecord::Arel::Nodes::Quoted.new(+"alpha")
      attr_val = items[:fallback]
      in_node = ValueRecord::Arel::Nodes::In.new(items[:code], [quoted_val, attr_val, ValueRecord::Arel::Nodes::Quoted.new(nil), 1])
      in_copy = in_node.clone

      expect(in_copy).to eql(in_node)
      expect(in_copy.right).not_to equal(in_node.right)
      expect(in_copy.right[0]).not_to equal(in_node.right[0])
      expect(in_copy.right[1]).not_to equal(in_node.right[1])

      in_copy.right[0].expr.replace("mutated")
      in_copy.right[1].name = "changed_col"

      expect(to_sql.compile(in_node)).to eq('"items"."code" IN (\'alpha\', "items"."fallback", NULL, 1)')
      expect(to_sql.compile(in_copy)).to eq('"items"."code" IN (\'mutated\', "items"."changed_col", NULL, 1)')

      # Non-node / immediate array elements (nil, Integer, true, Symbol) also clone safely.
      immediate_binary = ValueRecord::Arel::Nodes::Binary.new(items[:code], [nil, 1, true, :sym])
      expect(immediate_binary.clone).to eql(immediate_binary)

      not_in_node = ValueRecord::Arel::Nodes::NotIn.new(items[:code], [ValueRecord::Arel::Nodes::Quoted.new(+"beta")])
      not_in_copy = not_in_node.clone
      not_in_copy.right[0].expr.replace("gamma")
      expect(to_sql.compile(not_in_node)).to eq('"items"."code" NOT IN (\'beta\')')
      expect(to_sql.compile(not_in_copy)).to eq('"items"."code" NOT IN (\'gamma\')')

      # Cloned SelectManager with IN predicate stays isolated when its IN operand elements are mutated.
      manager = items.from.project(items[:id]).where(
        ValueRecord::Arel::Nodes::In.new(items[:code], [ValueRecord::Arel::Nodes::Quoted.new(+"keep")])
      )
      manager_copy = manager.clone
      manager_copy.constraints.first.right.first.expr.replace("overwrite")

      expect(manager.to_sql(to_sql)).to eq('SELECT "items"."id" FROM "items" WHERE "items"."code" IN (\'keep\')')
      expect(manager_copy.to_sql(to_sql)).to eq('SELECT "items"."id" FROM "items" WHERE "items"."code" IN (\'overwrite\')')

      # Array on @left is also deep-cloned.
      left_array_binary = ValueRecord::Arel::Nodes::Binary.new([ValueRecord::Arel::Nodes::Quoted.new(+"left")], nil)
      left_copy = left_array_binary.clone
      left_copy.left.first.expr.replace("mutated_left")
      expect(left_array_binary.left.first.expr).to eq("left")
    end
  end

  describe "6. Deep-cloning Matches#escape and NamedFunction#name" do
    it "isolates @escape on Matches and DoesNotMatch clones and handles nil escape" do
      items = ValueRecord::Arel::Table.new(:items)
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

      matches = items[:name].matches("%foo%", +"\\")
      matches_copy = matches.clone
      expect(matches_copy).to eql(matches)
      expect(matches_copy.escape).not_to equal(matches.escape)

      matches_copy.escape.expr.replace("!")
      expect(to_sql.compile(matches)).to eq(%("items"."name" LIKE '%foo%' ESCAPE E'\\\\'))
      expect(to_sql.compile(matches_copy)).to eq(%("items"."name" LIKE '%foo%' ESCAPE '!'))

      does_not_match = items[:name].does_not_match("%bar%", +"!")
      dnm_copy = does_not_match.clone
      dnm_copy.escape.expr.replace("#")
      expect(to_sql.compile(does_not_match)).to eq(%("items"."name" NOT LIKE '%bar%' ESCAPE '!'))
      expect(to_sql.compile(dnm_copy)).to eq(%("items"."name" NOT LIKE '%bar%' ESCAPE '#'))

      no_escape = items[:name].matches("%baz%")
      expect(no_escape.clone.escape).to be_nil
    end

    it "isolates @name on NamedFunction clones for both String and Symbol names" do
      items = ValueRecord::Arel::Table.new(:items)
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

      fn = ValueRecord::Arel::Nodes::NamedFunction.new(+"LOWER", [items[:name]])
      fn_copy = fn.clone
      expect(fn_copy).to eql(fn)
      expect(fn_copy.name).not_to equal(fn.name)

      fn_copy.name.replace("UPPER")
      expect(to_sql.compile(fn)).to eq('LOWER("items"."name")')
      expect(to_sql.compile(fn_copy)).to eq('UPPER("items"."name")')

      sym_fn = ValueRecord::Arel::Nodes::NamedFunction.new(:lower, [items[:name]])
      sym_copy = sym_fn.clone
      expect(sym_copy).to eql(sym_fn)
      expect(to_sql.compile(sym_copy)).to eq('lower("items"."name")')
    end
  end

  describe "7. Quoting identifier aliases in SelectManager#as and AliasPredication#as" do
    it "quotes reserved, uppercase, spaced, dotted, star, and embedded-quote aliases while keeping simple identifiers and Arel.sql intact" do
      items = ValueRecord::Arel::Table.new(:items)
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

      # SelectManager#as with reserved/unsafe/case-sensitive aliases
      {
        :order => '"order"',
        :join => '"join"',
        "MySub" => '"MySub"',
        "my sub" => '"my sub"',
        'bad"sub' => '"bad""sub"',
        "a.b" => '"a.b"',
        "*" => '"*"',
        "x; DROP TABLE items" => '"x; DROP TABLE items"'
      }.each do |alias_name, quoted|
        sub = items.from.project(items[:id]).as(alias_name)
        outer = ValueRecord::Arel::SelectManager.new(sub).project(sub[:id])
        expect(ValueRecord::Arel::Compiler.compile(outer).sql).to eq(
          %(SELECT #{quoted}."id" FROM (SELECT "items"."id" FROM "items") #{quoted})
        )
      end

      # SelectManager#as keeps simple non-reserved lowercase aliases and explicit Arel.sql unquoted
      simple_sub = items.from.project(items[:id]).as("subquery_for_count")
      expect(
        ValueRecord::Arel::Compiler.compile(ValueRecord::Arel::SelectManager.new(simple_sub).project(simple_sub[:id])).sql
      ).to eq('SELECT subquery_for_count."id" FROM (SELECT "items"."id" FROM "items") subquery_for_count')

      raw_sub = items.from.project(items[:id]).as(ValueRecord::Arel.sql("raw_sub"))
      expect(
        ValueRecord::Arel::Compiler.compile(ValueRecord::Arel::SelectManager.new(raw_sub).project(raw_sub[:id])).sql
      ).to eq('SELECT raw_sub."id" FROM (SELECT "items"."id" FROM "items") raw_sub')

      # AliasPredication#as with reserved/unsafe/case-sensitive aliases
      {
        :order => '"order"',
        :select => '"select"',
        "MyAlias" => '"MyAlias"',
        "my alias" => '"my alias"',
        'col"x' => '"col""x"',
        "*" => '"*"',
        "x; DROP TABLE items" => '"x; DROP TABLE items"'
      }.each do |alias_name, quoted|
        compiled = ValueRecord::Arel::Compiler.compile(items.from.project(items[:id].as(alias_name)))
        expect(compiled.sql).to eq(%(SELECT "items"."id" AS #{quoted} FROM "items"))
      end

      # AliasPredication#as keeps simple non-reserved lowercase aliases, CAST types, and explicit Arel.sql unquoted
      expect(to_sql.compile(items[:email].as(:user_email))).to eq('"items"."email" AS user_email')
      expect(to_sql.compile(items.cast(items[:age], "text"))).to eq('CAST("items"."age" AS text)')
      expect(to_sql.compile(items.cast(items[:age], "integer"))).to eq('CAST("items"."age" AS integer)')
      expect(to_sql.compile(items[:id].as(ValueRecord::Arel.sql("raw_alias")))).to eq('"items"."id" AS raw_alias')

      # Direct Nodes::As with plain String/Symbol right operand also quotes cleanly
      expect(to_sql.compile(ValueRecord::Arel::Nodes::As.new(items[:id], :order))).to eq('"items"."id" AS "order"')
      expect(to_sql.compile(ValueRecord::Arel::Nodes::As.new(items[:id], "my col"))).to eq('"items"."id" AS "my col"')
    end

    it "executes reserved, mixed-case, spaced, dotted, quoted, and star aliases cleanly on PostgreSQL 17" do
      with_transaction_adapter do |adapter|
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE p2_alias_items (
            id integer PRIMARY KEY,
            name text NOT NULL
          )
        SQL
        adapter.execute("INSERT INTO p2_alias_items (id, name) VALUES (1, 'alpha'), (2, 'beta')")

        t = ValueRecord::Arel::Table.new(:p2_alias_items)

        [:order, :join, "My Sub", 'bad"sub', "a.b", "*"].each do |sub_alias|
          sub = t.from.project(t[:id], t[:name]).order(t[:id].asc).as(sub_alias)
          outer = ValueRecord::Arel::SelectManager.new(sub).project(sub[:id], sub[:name])
          compiled = ValueRecord::Arel::Compiler.compile(outer)
          expect(adapter.execute(compiled.sql, compiled.binds).hashes).to eq([
            {"id" => 1, "name" => "alpha"},
            {"id" => 2, "name" => "beta"}
          ])
        end

        aliased_query = t.from.project(
          t[:id].as(:order),
          t[:name].as("My Name"),
          t[:name].as('col"x'),
          t[:name].as("*")
        ).order(t[:id].asc)
        compiled_aliased = ValueRecord::Arel::Compiler.compile(aliased_query)
        expect(adapter.execute(compiled_aliased.sql, compiled_aliased.binds).hashes).to eq([
          {"order" => 1, "My Name" => "alpha", 'col"x' => "alpha", "*" => "alpha"},
          {"order" => 2, "My Name" => "beta", 'col"x' => "beta", "*" => "beta"}
        ])

        # Relation#select continues to work with reserved/uppercase safe aliases and reject unsafe aliases.
        model = build_model(adapter, "p2_alias_items")
        rel = model.select(t[:id].as(:order), t[:name].as("MyName")).order(:id)
        expect(rel.first.to_h).to eq(order: 1, MyName: "alpha")
        expect { model.select(t[:id].as("x; DROP TABLE p2_alias_items")) }.to raise_error(ArgumentError)
        expect { model.select(t[:id].as("bad alias")) }.to raise_error(ArgumentError)
      end
    end
  end
end
