# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "value_record/arel"

RSpec.describe ValueRecord::Arel do
  describe "entry point and error hierarchy" do
    it "exposes .sql, .star, and .arel_node? without defining top-level ::Arel" do
      expect(defined?(::Arel)).to be_nil

      literal = ValueRecord::Arel.sql("COUNT(*)")
      expect(literal).to be_a(ValueRecord::Arel::Nodes::SqlLiteral)
      expect(literal).to eq("COUNT(*)")
      expect(ValueRecord::Arel.sql(literal)).to equal(literal)

      star = ValueRecord::Arel.star
      expect(star).to be_a(ValueRecord::Arel::Nodes::SqlLiteral)
      expect(star).to eq("*")
      expect(star.retryable).to be(true)

      users = ValueRecord::Arel::Table.new(:users)
      expect(ValueRecord::Arel.arel_node?(literal)).to be(true)
      expect(ValueRecord::Arel.arel_node?(users[:id])).to be(true)
      expect(ValueRecord::Arel.arel_node?(ValueRecord::Arel::Nodes::True.new)).to be(true)
      expect(ValueRecord::Arel.arel_node?("raw string")).to be(false)
      expect(ValueRecord::Arel.arel_node?(123)).to be(false)
    end

    it "nests Arel errors under ValueRecord::Error" do
      expect(ValueRecord::Arel::ArelError).to be < ValueRecord::Error
      expect(ValueRecord::Arel::BindError).to be < ValueRecord::Arel::ArelError
      expect(ValueRecord::Arel::EmptyJoinError).to be < ValueRecord::Arel::ArelError
      expect(ValueRecord::Arel::VisitorError).to be < ValueRecord::Arel::ArelError

      bind_err = ValueRecord::Arel::BindError.new("missing bind", "SELECT $1")
      expect(bind_err.message).to eq('missing bind in: "SELECT $1"')
      expect(ValueRecord::Arel::BindError.new("bad bind").message).to eq("bad bind")
    end
  end

  describe "Table and Attributes::Attribute" do
    it "represents tables, aliases, and attributes with value equality and no global engine" do
      expect(ValueRecord::Arel::Table).not_to respond_to(:engine)
      expect(ValueRecord::Arel::Table).not_to respond_to(:engine=)

      users = ValueRecord::Arel::Table.new(:users)
      same_users = ValueRecord::Arel::Table.new("users")
      aliased_users = ValueRecord::Arel::Table.new(:users, as: :authors)
      redundant_alias = ValueRecord::Arel::Table.new(:users, as: :users)

      expect(users.name).to eq("users")
      expect(users.table_alias).to be_nil
      expect(redundant_alias.table_alias).to be_nil
      expect(aliased_users.table_alias).to eq("authors")
      expect(users).to eq(same_users)
      expect(users.hash).to eq(same_users.hash)
      expect(users).not_to eq(aliased_users)

      table_alias = users.alias("u")
      expect(table_alias).to be_a(ValueRecord::Arel::Nodes::TableAlias)
      expect(table_alias.relation).to eq(users)
      expect(table_alias.name).to eq("u")
      expect(table_alias[:id].relation).to eq(table_alias)
      expect(table_alias[:id].name).to eq("id")

      id_attr = users[:id]
      expect(id_attr).to be_a(ValueRecord::Arel::Attributes::Attribute)
      expect(id_attr).to eq(same_users["id"])
      expect(id_attr.hash).to eq(same_users["id"].hash)
      expect(id_attr).not_to eq(users[:email])
    end
  end

  describe "predications, expressions, orderings, and boolean combinators" do
    it "builds comparison, membership, range, pattern, distinct, and aggregate nodes with value equality" do
      users = ValueRecord::Arel::Table.new(:users)

      eq_node = users[:name].eq("alice")
      expect(eq_node).to be_a(ValueRecord::Arel::Nodes::Equality)
      expect(eq_node).to eq(users[:name].eq("alice"))
      expect(eq_node.hash).to eq(users[:name].eq("alice").hash)
      expect(eq_node.equality?).to be(true)

      null_eq = users[:deleted_at].eq(nil)
      expect(null_eq.right.nil?).to be(true)
      expect(users[:deleted_at].not_eq(nil)).to be_a(ValueRecord::Arel::Nodes::NotEqual)

      expect(users[:age].gt(18)).to be_a(ValueRecord::Arel::Nodes::GreaterThan)
      expect(users[:age].gteq(18)).to be_a(ValueRecord::Arel::Nodes::GreaterThanOrEqual)
      expect(users[:age].lt(65)).to be_a(ValueRecord::Arel::Nodes::LessThan)
      expect(users[:age].lteq(65)).to be_a(ValueRecord::Arel::Nodes::LessThanOrEqual)
      expect(users[:role].in(%w[admin editor])).to be_a(ValueRecord::Arel::Nodes::In)
      expect(users[:role].not_in(["banned"])).to be_a(ValueRecord::Arel::Nodes::NotIn)
      expect(users[:age].between(18..65)).to be_a(ValueRecord::Arel::Nodes::Between)
      expect(users[:email].matches("%@example.com")).to be_a(ValueRecord::Arel::Nodes::Matches)
      expect(users[:email].does_not_match("%spam%")).to be_a(ValueRecord::Arel::Nodes::DoesNotMatch)
      expect(users[:bio].is_distinct_from(nil)).to be_a(ValueRecord::Arel::Nodes::IsDistinctFrom)
      expect(users[:bio].is_not_distinct_from("hi")).to be_a(ValueRecord::Arel::Nodes::IsNotDistinctFrom)

      expect(users[:status].eq_any(%w[active pending])).to be_a(ValueRecord::Arel::Nodes::Grouping)
      expect(users[:status].eq_all(%w[active verified])).to be_a(ValueRecord::Arel::Nodes::Grouping)
      expect(users[:status].not_eq_any(%w[deleted archived])).to be_a(ValueRecord::Arel::Nodes::Grouping)
      expect(users[:status].not_eq_all(%w[deleted archived])).to be_a(ValueRecord::Arel::Nodes::Grouping)

      expect(users[:id].count).to eq(ValueRecord::Arel::Nodes::Count.new([users[:id]], false))
      expect(users[:id].count(true)).to eq(ValueRecord::Arel::Nodes::Count.new([users[:id]], true))
      expect(users[:score].sum).to be_a(ValueRecord::Arel::Nodes::Sum)
      expect(users[:score].maximum).to be_a(ValueRecord::Arel::Nodes::Max)
      expect(users[:score].minimum).to be_a(ValueRecord::Arel::Nodes::Min)
      expect(users[:score].average).to be_a(ValueRecord::Arel::Nodes::Avg)
      expect(users[:score].as(:total_score)).to be_a(ValueRecord::Arel::Nodes::As)

      asc_order = users[:created_at].asc
      expect(asc_order).to be_a(ValueRecord::Arel::Nodes::Ascending)
      expect(asc_order.direction).to eq(:asc)
      expect(asc_order.reverse).to eq(users[:created_at].desc)
      expect(asc_order.nulls_last).to be_a(ValueRecord::Arel::Nodes::NullsLast)
      expect(asc_order.nulls_first.reverse).to eq(users[:created_at].desc.nulls_last)

      expect(ValueRecord::Arel::Nodes.build_quoted("raw")).to eq(ValueRecord::Arel::Nodes::Quoted.new("raw"))
      bind = ValueRecord::Arel::Nodes::BindParam.new("secret")
      id_attr = users[:id]
      expect(ValueRecord::Arel::Nodes.build_quoted(bind)).to equal(bind)
      expect(ValueRecord::Arel::Nodes.build_quoted(id_attr)).to equal(id_attr)
      expect(ValueRecord::Arel::Nodes.build_quoted(users)).to equal(users)
      literal = ValueRecord::Arel.sql("NOW()")
      expect(ValueRecord::Arel::Nodes.build_quoted(literal)).to equal(literal)
    end

    it "supports AND/OR/NOT grouping, factory methods, and predicate inversion" do
      users = ValueRecord::Arel::Table.new(:users)
      active = users[:active].eq(true)
      admin = users[:role].eq("admin")
      banned = users[:banned].eq(true)

      combined = active.or(admin).and(banned.not)
      expect(combined).to be_a(ValueRecord::Arel::Nodes::And)
      expect(combined.left).to be_a(ValueRecord::Arel::Nodes::Grouping)
      expect(combined.left.expr).to be_a(ValueRecord::Arel::Nodes::Or)
      expect(combined.right).to be_a(ValueRecord::Arel::Nodes::Not)

      expect(active.invert).to eq(users[:active].not_eq(true))
      expect(users[:active].not_eq(true).invert).to eq(active)
      expect(users[:id].in([1, 2]).invert).to eq(users[:id].not_in([1, 2]))
      expect(users[:id].not_in([1, 2]).invert).to eq(users[:id].in([1, 2]))
      expect(users[:age].gt(10).invert).to eq(users[:age].lteq(10))
      expect(users[:age].gteq(10).invert).to eq(users[:age].lt(10))
      expect(users[:age].lt(10).invert).to eq(users[:age].gteq(10))
      expect(users[:age].lteq(10).invert).to eq(users[:age].gt(10))
      expect(users[:bio].is_distinct_from(nil).invert).to eq(users[:bio].is_not_distinct_from(nil))
      expect(users[:bio].is_not_distinct_from(nil).invert).to eq(users[:bio].is_distinct_from(nil))

      grouping = users.create_grouping(active)
      and_node = users.create_and([active, admin])
      or_node = users.create_or([active, admin])
      not_node = users.create_not(active)
      true_node = users.create_true
      false_node = users.create_false

      expect(grouping.invert).to eq(ValueRecord::Arel::Nodes::Not.new(grouping))
      expect(and_node.invert).to eq(ValueRecord::Arel::Nodes::Not.new(and_node))
      expect(or_node.invert).to eq(ValueRecord::Arel::Nodes::Not.new(or_node))
      expect(not_node.invert).to eq(ValueRecord::Arel::Nodes::Not.new(not_node))
      expect(true_node.invert).to eq(ValueRecord::Arel::Nodes::Not.new(true_node))
      expect(false_node.invert).to eq(ValueRecord::Arel::Nodes::Not.new(false_node))

      expect(users.lower(users[:email])).to eq(ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [users[:email]]))
      expect(users.coalesce(users[:nickname], users[:name])).to eq(
        ValueRecord::Arel::Nodes::NamedFunction.new("COALESCE", [users[:nickname], users[:name]])
      )
      expect(users.cast(users[:age], "text")).to eq(
        ValueRecord::Arel::Nodes::NamedFunction.new("CAST", [users[:age].as("text")])
      )
    end
  end

  describe "SelectManager and TreeManager" do
    it "builds SELECT query trees with projections, joins, wheres, group, having, distinct, order, limit, offset, as, and exists" do
      users = ValueRecord::Arel::Table.new(:users)
      orders = ValueRecord::Arel::Table.new(:orders)

      manager = users.from
        .project(users[:id], users[:email])
        .join(orders).on(orders[:user_id].eq(users[:id]))
        .where(users[:active].eq(true))
        .group(users[:id])
        .having(orders[:id].count.gt(1))
        .distinct
        .order(users[:created_at].desc.nulls_last)
        .take(20)
        .skip(40)

      expect(manager).to be_a(ValueRecord::Arel::SelectManager)
      expect(manager.ast).to be_a(ValueRecord::Arel::Nodes::SelectStatement)
      expect(manager.projections).to eq([users[:id], users[:email]])
      expect(manager.constraints).to eq([users[:active].eq(true)])
      expect(manager.orders).to eq([users[:created_at].desc.nulls_last])
      expect(manager.limit).to eq(20)
      expect(manager.offset).to eq(40)
      expect(manager.exists).to eq(ValueRecord::Arel::Nodes::Exists.new(manager.ast))

      subquery_alias = manager.as(:active_users)
      expect(subquery_alias).to be_a(ValueRecord::Arel::Nodes::TableAlias)
      expect(subquery_alias.name).to eq("active_users")

      expect { users.join("") }.to raise_error(ValueRecord::Arel::EmptyJoinError)
    end

    it "clones two independent query branches from one base SelectManager without mutating the base or sibling" do
      users = ValueRecord::Arel::Table.new(:users)
      orders = ValueRecord::Arel::Table.new(:orders)

      base = users.from
        .project(users[:id])
        .join(orders).on(orders[:user_id].eq(users[:id]))
        .where(users[:active].eq(true))
        .order(users[:id].asc)
        .take(10)
        .skip(0)

      branch_a = base.clone
        .project(users[:email])
        .where(users[:role].eq("admin"))
        .order(users[:created_at].desc)
        .take(5)
        .skip(15)
        .distinct
        .group(users[:id])
        .having(orders[:total].sum.gt(100))

      branch_b = base.clone
        .project(users[:name])
        .where(users[:role].eq("member"))
        .order(users[:name].asc)
        .take(25)
        .skip(50)
        .outer_join(ValueRecord::Arel::Table.new(:profiles)).on(
          ValueRecord::Arel::Table.new(:profiles)[:user_id].eq(users[:id])
        )

      expect(base.projections).to eq([users[:id]])
      expect(base.constraints).to eq([users[:active].eq(true)])
      expect(base.orders).to eq([users[:id].asc])
      expect(base.limit).to eq(10)
      expect(base.offset).to eq(0)
      expect(base.ast.cores.first.set_quantifier).to be_nil
      expect(base.ast.cores.first.groups).to be_empty
      expect(base.ast.cores.first.havings).to be_empty
      expect(base.join_sources.size).to eq(1)

      expect(branch_a.projections).to eq([users[:id], users[:email]])
      expect(branch_a.constraints).to eq([users[:active].eq(true), users[:role].eq("admin")])
      expect(branch_a.orders).to eq([users[:id].asc, users[:created_at].desc])
      expect(branch_a.limit).to eq(5)
      expect(branch_a.offset).to eq(15)
      expect(branch_a.join_sources.size).to eq(1)

      expect(branch_b.projections).to eq([users[:id], users[:name]])
      expect(branch_b.constraints).to eq([users[:active].eq(true), users[:role].eq("member")])
      expect(branch_b.orders).to eq([users[:id].asc, users[:name].asc])
      expect(branch_b.limit).to eq(25)
      expect(branch_b.offset).to eq(50)
      expect(branch_b.ast.cores.first.set_quantifier).to be_nil
      expect(branch_b.join_sources.size).to eq(2)
    end

    it "requires an explicit visitor for TreeManager#to_sql, SelectManager#where_sql, and Node#to_sql" do
      users = ValueRecord::Arel::Table.new(:users)
      manager = users.from.project(users[:id]).where(users[:id].eq(1))

      expect { manager.to_sql }.to raise_error(ArgumentError, /visitor/i)
      expect { manager.to_sql(Object.new) }.to raise_error(ArgumentError, /accept/i)
      expect { manager.where_sql }.to raise_error(ArgumentError, /visitor/i)
      expect { users[:id].eq(1).to_sql }.to raise_error(ArgumentError, /visitor/i)
    end
  end

  describe "Visitors::Visitor, Collectors::SQLString, Quoter, and Visitors::ToSql" do
    it "dispatches ValueRecord::Arel::Nodes::*, subclasses, and anonymous subclasses while rejecting unsupported objects" do
      visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      users = ValueRecord::Arel::Table.new(:users)

      expect { ValueRecord::Arel::Visitors::ToSql.new(nil) }.to raise_error(ArgumentError)

      named_subclass = Class.new(ValueRecord::Arel::Nodes::Equality)
      stub_const("CustomEqualityNode", named_subclass)
      custom_eq = CustomEqualityNode.new(users[:id], ValueRecord::Arel::Nodes.build_quoted(7))
      expect(visitor.compile(custom_eq)).to eq('"users"."id" = 7')

      anon_subclass = Class.new(ValueRecord::Arel::Nodes::Equality)
      anon_eq = anon_subclass.new(users[:id], ValueRecord::Arel::Nodes.build_quoted(8))
      expect(visitor.compile(anon_eq)).to eq('"users"."id" = 8')

      expect { visitor.compile(Object.new) }.to raise_error(ValueRecord::Arel::Visitors::UnsupportedVisitError)
      expect { visitor.compile("raw sql") }.to raise_error(ValueRecord::Arel::Visitors::UnsupportedVisitError)
      expect(ValueRecord::Arel::Visitors::UnsupportedVisitError).to be < ValueRecord::Arel::VisitorError
    end

    it "compiles SELECT statements, joins, predicates, grouping, ordering, aggregates, and bind params cleanly" do
      quoter = ValueRecord::Arel::Quoter.new
      visitor = ValueRecord::Arel::Visitors::ToSql.new(quoter)
      users = ValueRecord::Arel::Table.new(:users)
      orders = ValueRecord::Arel::Table.new(:orders)

      grouped_condition = users[:role].eq("admin").or(users[:role].eq("editor")).and(users[:banned].eq(true).not)
      subquery = orders.from.project(orders[:user_id]).where(orders[:total].gteq(100))

      query = users.from
        .distinct
        .project(users[:id], users[:email].as(:user_email), orders[:id].count(true).as(:order_count))
        .outer_join(orders).on(orders[:user_id].eq(users[:id]))
        .where(grouped_condition)
        .where(users[:deleted_at].eq(nil))
        .where(users[:confirmed_at].not_eq(nil))
        .where(users[:age].between(18..65))
        .where(users[:id].in(subquery))
        .where(users[:status].not_in(%w[suspended closed]))
        .where(users[:token].eq(ValueRecord::Arel::Nodes::BindParam.new("tok_123")))
        .group(users[:id], users[:email])
        .having(orders[:id].count.gt(0))
        .order(users[:created_at].desc.nulls_last, users[:id].asc.nulls_first)
        .take(25)
        .skip(50)

      expected_sql = [
        'SELECT DISTINCT "users"."id", "users"."email" AS user_email, COUNT(DISTINCT "orders"."id") AS order_count',
        'FROM "users" LEFT OUTER JOIN "orders" ON "orders"."user_id" = "users"."id"',
        'WHERE ("users"."role" = \'admin\' OR "users"."role" = \'editor\')',
        'AND NOT ("users"."banned" = TRUE)',
        'AND "users"."deleted_at" IS NULL',
        'AND "users"."confirmed_at" IS NOT NULL',
        'AND "users"."age" BETWEEN 18 AND 65',
        'AND "users"."id" IN (SELECT "orders"."user_id" FROM "orders" WHERE "orders"."total" >= 100)',
        'AND "users"."status" NOT IN (\'suspended\', \'closed\')',
        'AND "users"."token" = ?',
        'GROUP BY "users"."id", "users"."email"',
        'HAVING COUNT("orders"."id") > 0',
        'ORDER BY "users"."created_at" DESC NULLS LAST, "users"."id" ASC NULLS FIRST',
        "LIMIT 25 OFFSET 50"
      ].join(" ")

      expect(query.to_sql(visitor)).to eq(expected_sql)
      expect(visitor.compile(query.ast)).to eq(expected_sql)
      expect(query.where_sql(visitor)).to start_with("WHERE ")

      expect(users[:id].in([]).to_sql(visitor)).to eq("1=0")
      expect(users[:id].not_in([]).to_sql(visitor)).to eq("1=1")
      expect(users[:name].matches("O'Brien%", "\\").to_sql(visitor)).to eq(%("users"."name" LIKE 'O''Brien%' ESCAPE E'\\\\'))
      expect(users[:name].does_not_match("%spam%").to_sql(visitor)).to eq(%("users"."name" NOT LIKE '%spam%'))
      expect(users[:age].lt(10).to_sql(visitor)).to eq('"users"."age" < 10')
      expect(users[:age].lteq(10).to_sql(visitor)).to eq('"users"."age" <= 10')
      expect(query.exists.to_sql(visitor)).to eq("EXISTS (#{expected_sql})")
      expect(ValueRecord::Arel::Nodes::True.new.to_sql(visitor)).to eq("TRUE")
      expect(ValueRecord::Arel::Nodes::False.new.to_sql(visitor)).to eq("FALSE")
    end

    it "compiles two cloned SelectManager branches independently and deterministically across repeated visits" do
      visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      users = ValueRecord::Arel::Table.new(:users)

      base = users.from.project(users[:id]).where(users[:active].eq(true))
      admins = base.clone.where(users[:role].eq("admin")).order(users[:id].asc).take(5)
      members = base.clone.project(users[:email]).where(users[:role].eq("member")).order(users[:email].desc).skip(10)

      base_sql = 'SELECT "users"."id" FROM "users" WHERE "users"."active" = TRUE'
      admins_sql = 'SELECT "users"."id" FROM "users" WHERE "users"."active" = TRUE AND "users"."role" = \'admin\' ORDER BY "users"."id" ASC LIMIT 5'
      members_sql = 'SELECT "users"."id", "users"."email" FROM "users" WHERE "users"."active" = TRUE AND "users"."role" = \'member\' ORDER BY "users"."email" DESC OFFSET 10'

      expect(base.to_sql(visitor)).to eq(base_sql)
      expect(admins.to_sql(visitor)).to eq(admins_sql)
      expect(members.to_sql(visitor)).to eq(members_sql)

      # Repeated visits stay deterministic and never mutate the AST.
      expect(admins.to_sql(visitor)).to eq(admins_sql)
      expect(members.to_sql(visitor)).to eq(members_sql)
      expect(base.to_sql(visitor)).to eq(base_sql)
    end

    it "compiles join variants, table aliases, schema-qualified tables, and distinct-from comparisons" do
      quoter = ValueRecord::Arel::Quoter.new
      visitor = ValueRecord::Arel::Visitors::ToSql.new(quoter)

      users = ValueRecord::Arel::Table.new("public.users")
      authors = users.alias("authors")
      posts = ValueRecord::Arel::Table.new(:posts)

      query = users.from
        .project(ValueRecord::Arel.star)
        .join(posts, ValueRecord::Arel::Nodes::FullOuterJoin).on(posts[:user_id].eq(users[:id]))
        .join(authors, ValueRecord::Arel::Nodes::RightOuterJoin).on(authors[:id].eq(posts[:author_id]))
        .join(ValueRecord::Arel.sql("CROSS JOIN tags"))

      expect(query.to_sql(visitor)).to eq(
        'SELECT * FROM "public"."users" ' \
        'FULL OUTER JOIN "posts" ON "posts"."user_id" = "public"."users"."id" ' \
        'RIGHT OUTER JOIN "public"."users" "authors" ON "authors"."id" = "posts"."author_id" ' \
        "CROSS JOIN tags"
      )
      expect { users.join("CROSS JOIN tags").to_sql(visitor) }.to raise_error(
        ValueRecord::Arel::Visitors::UnsupportedVisitError
      )

      expect(users[:bio].is_distinct_from(nil).to_sql(visitor)).to eq('"public"."users"."bio" IS NOT NULL')
      expect(users[:bio].is_not_distinct_from(nil).to_sql(visitor)).to eq('"public"."users"."bio" IS NULL')
      expect(users[:bio].is_distinct_from("hello").to_sql(visitor)).to eq(
        'CASE WHEN "public"."users"."bio" = \'hello\' OR ("public"."users"."bio" IS NULL AND \'hello\' IS NULL) THEN 0 ELSE 1 END = 1'
      )
      expect(quoter.quote_table_name('weird"table')).to eq('"weird""table"')
      expect(quoter.quote(Float::INFINITY)).to eq("'Infinity'")
    end
  end

  describe "isolation and Rails coexistence", :isolation do
    it "compiles writes without loading Record, Rails or pg" do
      script = <<~RUBY
        require "value_record/arel/write_compiler"

        compiler = ValueRecord::Arel::WriteCompiler.new
        query = compiler.compile_update(table: :users, assignments: {active: false}, where: {id: 42})
        abort "Unexpected binds" unless query.binds == [false, 42]
        abort "Loaded Record" if defined?(ValueRecord::Record)
        abort "Loaded Rails" if defined?(::Arel) || defined?(ActiveRecord)
        abort "Loaded pg" if defined?(PG)
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
        expect(status).to be_success, stderr
      end
    end

    it "coexists with Rails activerecord 8.1.4.1 without colliding constants or compilation" do
      script = <<~'RUBY'
        abort "Expected ActiveRecord 8.1.4.1" unless ActiveRecord.gem_version.to_s == "8.1.4.1"
        abort "Constants collided" if ::Arel::Table.equal?(ValueRecord::Arel::Table)
        abort "Engine leaked" if ValueRecord::Arel::Table.respond_to?(:engine)

        rails_users = ::Arel::Table.new(:users)
        rails_collector = ::Arel::Collectors::SQLString.new
        rails_quoter = Object.new
        def rails_quoter.quote_table_name(name) = %("#{name}")
        def rails_quoter.quote_column_name(name) = %("#{name}")
        def rails_quoter.quote(val) = val.is_a?(String) ? "'#{val}'" : val.to_s
        rails_visitor = ::Arel::Visitors::ToSql.new(rails_quoter)
        rails_sql = rails_visitor.accept(rails_users.project(rails_users[:id]).where(rails_users[:name].eq("alice")).ast, rails_collector).value

        vr_users = ValueRecord::Arel::Table.new(:users)
        vr_visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
        vr_sql = vr_users.from.project(vr_users[:id]).where(vr_users[:name].eq("alice")).to_sql(vr_visitor)

        expected = 'SELECT "users"."id" FROM "users" WHERE "users"."name" = \'alice\''
        abort "Rails SQL mismatch: #{rails_sql}" unless rails_sql == expected
        abort "ValueRecord SQL mismatch: #{vr_sql}" unless vr_sql == expected

        begin
          vr_visitor.compile(rails_users)
          abort "Expected ValueRecord visitor to reject foreign ::Arel::Table"
        rescue ValueRecord::Arel::Visitors::UnsupportedVisitError
          # Expected isolation between ::Arel and ValueRecord::Arel visitors.
        end
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3(
          {"RUBYOPT" => ""},
          RbConfig.ruby, "-Ilib", "-ractive_record", "-rvalue_record/arel", "-e", script
        )
        expect(status).to be_success, stderr
      end
    end

    it "loads value_record/arel without pg, Rails, Sequel, or Ruby core monkey-patches" do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record/arel"
        after = snapshot.call

        core_classes.each do |klass|
          added_instance = after[klass][0] - before[klass][0]
          added_singleton = after[klass][1] - before[klass][1]
          unless added_instance.empty? && added_singleton.empty?
            abort "Core class #{klass} patched: instance=#{added_instance.inspect}, singleton=#{added_singleton.inspect}"
          end
        end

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

  describe "upstream attribution headers" do
    it "includes the exact pinned Rails v8.1.4.1 header in every adapted file under lib/value_record/arel" do
      root = File.expand_path("../..", __dir__)
      arel_files = [File.join(root, "lib/value_record/arel.rb")] +
        Dir.glob(File.join(root, "lib/value_record/arel/**/*.rb")).sort
      original_files = [
        File.join(root, "lib/value_record/arel/bind_value.rb"),
        File.join(root, "lib/value_record/arel/compiler.rb"),
        File.join(root, "lib/value_record/arel/quoter.rb"),
        File.join(root, "lib/value_record/arel/write_compiler.rb")
      ]
      adapted_files = arel_files - original_files

      expect(adapted_files).not_to be_empty

      adapted_files.each do |path|
        relative = path.delete_prefix("#{root}/lib/value_record/")
        lines = File.readlines(path, chomp: true).first(6)

        expect(lines[0]).to eq("# frozen_string_literal: true"), "Missing frozen_string_literal in #{path}"
        expect(lines[1]).to eq(""), "Missing blank line after magic comment in #{path}"
        expect(lines[2]).to eq("# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)"),
          "Missing Rails revision header in #{path}"
        expect(lines[3]).to eq("# Source: activerecord/lib/#{relative}"), "Unexpected Source header in #{path}"
        expect(lines[4]).to eq("# License: MIT (see THIRD_PARTY_NOTICES.md)"), "Missing License header in #{path}"
        expect(lines[5]).to match(/\A# Local changes: .+/), "Missing Local changes header in #{path}"
      end
    end
  end
end
