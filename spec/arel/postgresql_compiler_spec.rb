# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "value_record/arel"

RSpec.describe "PostgreSQL Arel compiler and binds" do
  describe ValueRecord::Arel::BindValue do
    it "wraps values as immutable Data structs with optional name, type serialization, nil?, and unboundable?" do
      plain = ValueRecord::Arel::BindValue.wrap("alice")
      expect(plain).to be_a(Data)
      expect(plain).to be_frozen
      expect(plain.name).to be_nil
      expect(plain.value).to eq("alice")
      expect(plain.type).to be_nil
      expect(plain.value_for_database).to eq("alice")
      expect(plain.value_before_type_cast).to eq("alice")
      expect(plain.nil?).to be(false)
      expect(plain.unboundable?).to be(false)
      expect(ValueRecord::Arel::BindValue.wrap(plain)).to equal(plain)

      named = ValueRecord::Arel::BindValue.new(value: "bob", name: :username)
      expect(named.name).to eq(:username)
      expect(named.value).to eq("bob")

      nil_bind = ValueRecord::Arel::BindValue.wrap(nil, name: :deleted_at)
      expect(nil_bind.nil?).to be(true)
      expect(ValueRecord::Arel::Nodes::BindParam.new(nil_bind).nil?).to be(true)

      serializer = Object.new
      def serializer.serialize(val)
        val.to_s.upcase
      end

      def serializer.unboundable?(val)
        (val == :too_large) ? 1 : false
      end

      typed = ValueRecord::Arel::BindValue.wrap("hello", name: :greeting, type: serializer)
      expect(ValueRecord::Arel::BindValue.wrap(typed, name: :greeting, type: serializer)).to equal(typed)
      expect(ValueRecord::Arel::BindValue.wrap(typed, name: :greeting)).to equal(typed)
      expect(typed.value_for_database).to eq("HELLO")
      expect(typed.value).to eq("hello")
      expect(typed.unboundable?).to be(false)

      unboundable = ValueRecord::Arel::BindValue.wrap(:too_large, type: serializer)
      expect(unboundable.unboundable?).to eq(1)
      expect(ValueRecord::Arel::Nodes::BindParam.new(unboundable).unboundable?).to eq(1)
    end
  end

  describe "bind and composite collectors" do
    it "collects SQL placeholders ($1, $2, ...) and bind objects in traversal order via Composite" do
      sql_collector = ValueRecord::Arel::Collectors::SQLString.new
      bind_collector = ValueRecord::Arel::Collectors::Bind.new
      composite = ValueRecord::Arel::Collectors::Composite.new(sql_collector, bind_collector)

      first = ValueRecord::Arel::BindValue.wrap("alice", name: :name)
      second = ValueRecord::Arel::BindValue.wrap(30, name: :age)
      third = ValueRecord::Arel::BindValue.wrap("admin", name: :role)

      composite << 'SELECT * FROM "users" WHERE "name" = '
      composite.add_bind(first) { |i| "$#{i}" }
      composite << ' AND "age" > '
      composite.add_bind(second) { |i| "$#{i}" }
      composite << ' AND "role" IN ('
      composite.add_binds([third]) { |i| "$#{i}" }
      composite << ")"

      sql, binds = composite.value
      expect(sql).to eq('SELECT * FROM "users" WHERE "name" = $1 AND "age" > $2 AND "role" IN ($3)')
      expect(binds).to eq([first, second, third])
      expect(bind_collector.value).to eq([first, second, third])

      composite.retryable = false
      expect(composite.retryable).to be(false)
      expect(sql_collector.retryable).to be(false)
      expect(bind_collector.retryable).to be(false)
    end
  end

  describe "Visitors::PostgreSQL" do
    it "compiles PostgreSQL ILIKE, LIKE, DISTINCT ON, IS DISTINCT FROM, CROSS JOIN, and $N binds with any narrow quoter" do
      custom_quoter = Object.new
      def custom_quoter.quote_table_name(name)
        name.to_s.split(".").map { |part| "[#{part}]" }.join(".")
      end

      def custom_quoter.quote_column_name(name)
        "[#{name}]"
      end

      def custom_quoter.quote(value)
        value.nil? ? "NULL" : "'#{value}'"
      end

      visitor = ValueRecord::Arel::Visitors::PostgreSQL.new(custom_quoter)
      users = ValueRecord::Arel::Table.new(:users)
      roles = ValueRecord::Arel::Table.new(:roles)
      bind = ->(val) { ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(val)) }

      query = users.from
        .distinct_on(users[:org_id])
        .project(users[:id], users[:email])
        .join(roles)
        .where(users[:email].matches(bind.call("%@example.com"), "\\"))
        .where(users[:name].matches(bind.call("Admin%"), nil, true))
        .where(users[:bio].does_not_match(bind.call("%spam%")))
        .where(users[:code].does_not_match(bind.call("TEST%"), nil, true))
        .where(users[:nickname].is_distinct_from(bind.call("anon")))
        .where(users[:tag].is_not_distinct_from(bind.call("vip")))

      collector = ValueRecord::Arel::Collectors::Composite.new(
        ValueRecord::Arel::Collectors::SQLString.new,
        ValueRecord::Arel::Collectors::Bind.new
      )
      sql, binds = visitor.accept(query.ast, collector).value

      expect(sql).to eq(
        "SELECT DISTINCT ON ( [users].[org_id] ) [users].[id], [users].[email] " \
        "FROM [users] CROSS JOIN [roles] " \
        "WHERE [users].[email] ILIKE $1 ESCAPE '\\' " \
        "AND [users].[name] LIKE $2 " \
        "AND [users].[bio] NOT ILIKE $3 " \
        "AND [users].[code] NOT LIKE $4 " \
        "AND [users].[nickname] IS DISTINCT FROM $5 " \
        "AND [users].[tag] IS NOT DISTINCT FROM $6"
      )
      expect(binds.map(&:value_for_database)).to eq(["%@example.com", "Admin%", "%spam%", "TEST%", "anon", "vip"])
    end
  end

  describe ValueRecord::Arel::Quoter do
    it "quotes schema-qualified tables, embedded quotes, reserved words, Unicode identifiers, and preserves SqlLiteral and star" do
      quoter = ValueRecord::Arel::Quoter.new

      expect(quoter.quote_table_name("users")).to eq('"users"')
      expect(quoter.quote_table_name("audit.user_events")).to eq('"audit"."user_events"')
      expect(quoter.quote_table_name("order")).to eq('"order"')
      expect(quoter.quote_table_name("User")).to eq('"User"')
      expect(quoter.quote_table_name("café_users")).to eq('"café_users"')
      expect(quoter.quote_table_name('audit.weird"table')).to eq('"audit"."weird""table"')
      expect(quoter.quote_table_name(ValueRecord::Arel.sql("raw.table"))).to eq("raw.table")

      expect(quoter.quote_column_name('weird"col')).to eq('"weird""col"')
      expect(quoter.quote_column_name("order")).to eq('"order"')
      expect(quoter.quote_column_name("User")).to eq('"User"')
      expect(quoter.quote_column_name("café_name")).to eq('"café_name"')
      expect(quoter.quote_column_name("*")).to eq("*")
      expect(quoter.quote_column_name(ValueRecord::Arel.star)).to eq("*")
      expect(quoter.quote_column_name(ValueRecord::Arel.sql("COUNT(*)"))).to eq("COUNT(*)")

      expect(quoter.quote(nil)).to eq("NULL")
      expect(quoter.quote(true)).to eq("TRUE")
      expect(quoter.quote(false)).to eq("FALSE")
      expect(quoter.quote(42)).to eq("42")
      expect(quoter.quote("O'Reilly")).to eq("'O''Reilly'")
      expect(quoter.quote(ValueRecord::Arel.sql("NOW()"))).to eq("NOW()")
    end
  end

  describe ValueRecord::Arel::Compiler do
    it "numbers binds sequentially ($1..$N) across nested boolean groups, BETWEEN, IN, subqueries, HAVING, LIMIT, and OFFSET" do
      users = ValueRecord::Arel::Table.new(:users)
      orders = ValueRecord::Arel::Table.new(:orders)
      bind = ->(val, name = nil) { ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(val, name: name)) }

      grouped = users[:role].eq(bind.call("admin", :role))
        .or(users[:role].eq(bind.call("editor", :role)))
        .and(users[:banned].eq(bind.call(true, :banned)).not)

      age_between = ValueRecord::Arel::Nodes::Between.new(
        users[:age],
        ValueRecord::Arel::Nodes::And.new([bind.call(18, :age), bind.call(65, :age)])
      )

      subquery = orders.from
        .project(orders[:user_id])
        .where(orders[:status].eq(bind.call("paid", :status)))
        .where(orders[:total].gteq(bind.call(100, :total)))

      query = users.from
        .project(users[:id], orders[:id].count.as(:order_count))
        .join(orders).on(orders[:user_id].eq(users[:id]))
        .where(grouped)
        .where(age_between)
        .where(users[:country].in([bind.call("US"), bind.call("CA")]))
        .where(users[:id].in(subquery))
        .group(users[:id])
        .having(orders[:id].count.gt(bind.call(2, :min_orders)))
        .order(users[:id].asc)
        .take(bind.call(25, :limit))
        .skip(bind.call(50, :offset))

      compiled = ValueRecord::Arel::Compiler.compile(query)

      expect(compiled).to be_a(ValueRecord::Arel::CompiledQuery)
      expect(compiled).to be_frozen
      expect(compiled.sql).to be_frozen
      expect(compiled.binds).to be_frozen
      expect(compiled.sql).to eq(
        'SELECT "users"."id", COUNT("orders"."id") AS order_count ' \
        'FROM "users" INNER JOIN "orders" ON "orders"."user_id" = "users"."id" ' \
        'WHERE ("users"."role" = $1 OR "users"."role" = $2) ' \
        'AND NOT ("users"."banned" = $3) ' \
        'AND "users"."age" BETWEEN $4 AND $5 ' \
        'AND "users"."country" IN ($6, $7) ' \
        'AND "users"."id" IN (SELECT "orders"."user_id" FROM "orders" WHERE "orders"."status" = $8 AND "orders"."total" >= $9) ' \
        'GROUP BY "users"."id" ' \
        'HAVING COUNT("orders"."id") > $10 ' \
        'ORDER BY "users"."id" ASC ' \
        "LIMIT $11 OFFSET $12"
      )
      expect(compiled.binds).to eq(["admin", "editor", true, 18, 65, "US", "CA", "paid", 100, 2, 25, 50])
    end

    it "assigns distinct sequential placeholders for repeated identical values and compiles raw AST nodes" do
      users = ValueRecord::Arel::Table.new(:users)
      first = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("Sam", name: :first_name))
      last = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("Sam", name: :last_name))
      predicate = users[:first_name].eq(first).or(users[:last_name].eq(last))

      compiled = ValueRecord::Arel::Compiler.compile(predicate)

      expect(compiled.sql).to eq('("users"."first_name" = $1 OR "users"."last_name" = $2)')
      expect(compiled.binds).to eq(["Sam", "Sam"])
    end

    it "quotes schema-qualified tables, embedded quotes, reserved words, and Unicode identifiers in compiled SQL" do
      events = ValueRecord::Arel::Table.new("audit.user_events")
      order_table = ValueRecord::Arel::Table.new("order")
      cafe_users = ValueRecord::Arel::Table.new("café_users")
      bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("ok"))

      query = events.from
        .project(events['weird"col'], order_table["User"], cafe_users["café_name"])
        .join(order_table).on(order_table[:id].eq(events[:order_id]))
        .join(cafe_users).on(cafe_users[:id].eq(events[:user_id]))
        .where(events['weird"col'].eq(bind))

      compiled = ValueRecord::Arel::Compiler.compile(query)

      expect(compiled.sql).to eq(
        'SELECT "audit"."user_events"."weird""col", "order"."User", "café_users"."café_name" ' \
        'FROM "audit"."user_events" ' \
        'INNER JOIN "order" ON "order"."id" = "audit"."user_events"."order_id" ' \
        'INNER JOIN "café_users" ON "café_users"."id" = "audit"."user_events"."user_id" ' \
        'WHERE "audit"."user_events"."weird""col" = $1'
      )
      expect(compiled.binds).to eq(["ok"])
    end

    it "compiles nil equality and inequality to IS NULL / IS NOT NULL with zero binds while binding IS DISTINCT FROM cleanly" do
      users = ValueRecord::Arel::Table.new(:users)
      nil_bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(nil, name: :deleted_at))
      raw_nil_bind = ValueRecord::Arel::Nodes::BindParam.new(nil)
      distinct_bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("active", name: :status))
      distinct_nil_bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(nil, name: :archived_at))
      active_bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(true, name: :active))

      expect(ValueRecord::Arel::Compiler.compile(users[:deleted_at].eq(nil_bind))).to eq(
        ValueRecord::Arel::CompiledQuery.new(sql: '"users"."deleted_at" IS NULL', binds: [])
      )
      expect(ValueRecord::Arel::Compiler.compile(users[:deleted_at].not_eq(nil_bind))).to eq(
        ValueRecord::Arel::CompiledQuery.new(sql: '"users"."deleted_at" IS NOT NULL', binds: [])
      )
      expect(ValueRecord::Arel::Compiler.compile(users[:deleted_at].eq(raw_nil_bind))).to eq(
        ValueRecord::Arel::CompiledQuery.new(sql: '"users"."deleted_at" IS NULL', binds: [])
      )
      expect(ValueRecord::Arel::Compiler.compile(users[:deleted_at].eq(nil))).to eq(
        ValueRecord::Arel::CompiledQuery.new(sql: '"users"."deleted_at" IS NULL', binds: [])
      )
      expect(ValueRecord::Arel::Compiler.compile(users[:deleted_at].not_eq(nil))).to eq(
        ValueRecord::Arel::CompiledQuery.new(sql: '"users"."deleted_at" IS NOT NULL', binds: [])
      )

      query = users.from
        .project(users[:id])
        .where(users[:deleted_at].eq(nil_bind))
        .where(users[:confirmed_at].not_eq(nil_bind))
        .where(users[:role].in([]))
        .where(users[:tier].not_in([]))
        .where(users[:status].is_distinct_from(distinct_bind))
        .where(users[:archived_at].is_not_distinct_from(distinct_nil_bind))
        .where(users[:active].eq(active_bind))

      compiled = ValueRecord::Arel::Compiler.compile(query)
      expect(compiled.sql).to eq(
        'SELECT "users"."id" FROM "users" ' \
        'WHERE "users"."deleted_at" IS NULL ' \
        'AND "users"."confirmed_at" IS NOT NULL ' \
        "AND 1=0 " \
        "AND 1=1 " \
        'AND "users"."status" IS DISTINCT FROM $1 ' \
        'AND "users"."archived_at" IS NOT DISTINCT FROM $2 ' \
        'AND "users"."active" = $3'
      )
      expect(compiled.binds).to eq(["active", nil, true])
    end

    it "keeps apostrophes, Unicode, SQL injection payloads, and placeholder-like user values out of compiled SQL" do
      users = ValueRecord::Arel::Table.new(:users)
      apostrophe = "O'Reilly"
      unicode = "日本語 🚀"
      injection = "' OR '1'='1'; DROP TABLE users; --"
      placeholder_text = "$1 and $2"

      bind = ->(val) { ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(val)) }

      query = users.from
        .project(users[:id])
        .where(users[:last_name].eq(bind.call(apostrophe)))
        .where(users[:bio].eq(bind.call(unicode)))
        .where(users[:email].matches(bind.call(injection)))
        .where(users[:note].eq(bind.call(placeholder_text)))

      compiled = ValueRecord::Arel::Compiler.compile(query)

      expect(compiled.sql).to eq(
        'SELECT "users"."id" FROM "users" ' \
        'WHERE "users"."last_name" = $1 ' \
        'AND "users"."bio" = $2 ' \
        'AND "users"."email" ILIKE $3 ' \
        'AND "users"."note" = $4'
      )
      expect(compiled.binds).to eq([apostrophe, unicode, injection, placeholder_text])
      expect(compiled.sql).not_to include(apostrophe)
      expect(compiled.sql).not_to include("Reilly")
      expect(compiled.sql).not_to include(unicode)
      expect(compiled.sql).not_to include("DROP TABLE")
      expect(compiled.sql).not_to include(placeholder_text)
      expect(compiled.inspect).to include("bind_count=4")
      expect(compiled.inspect).not_to include(apostrophe)
      expect(compiled.inspect).not_to include(injection)
      expect(compiled.to_s).to eq(compiled.inspect)
    end

    it "serializes custom BindValue types without mutating AST or BindValue, preserves BindValues on demand, and is repeatable" do
      users = ValueRecord::Arel::Table.new(:users)
      downcase_type = Object.new
      def downcase_type.serialize(value)
        value.strip.downcase
      end

      raw_value = +"  Alice@Example.COM  "
      email_bind = ValueRecord::Arel::BindValue.wrap(raw_value, name: :email, type: downcase_type)
      raw_param = ValueRecord::Arel::Nodes::BindParam.new(42)

      query = users.from
        .project(users[:id])
        .where(users[:email].eq(ValueRecord::Arel::Nodes::BindParam.new(email_bind)))
        .where(users[:org_id].eq(raw_param))

      compiler = ValueRecord::Arel::Compiler.new
      first_run = compiler.compile(query)
      second_run = compiler.compile(query)
      with_bind_values = compiler.compile_with_bind_values(query)

      expected_sql = 'SELECT "users"."id" FROM "users" WHERE "users"."email" = $1 AND "users"."org_id" = $2'
      expect(first_run.sql).to eq(expected_sql)
      expect(first_run.binds).to eq(["alice@example.com", 42])
      expect(second_run).to eq(first_run)

      expect(with_bind_values.sql).to eq(expected_sql)
      expect(with_bind_values.binds).to eq([email_bind, 42])
      expect(with_bind_values.binds.first).to equal(email_bind)
      expect(email_bind.value).to eq("  Alice@Example.COM  ")
      expect(raw_value).to eq("  Alice@Example.COM  ")

      custom_quoter = Object.new
      def custom_quoter.quote_table_name(name) = "<#{name}>"
      def custom_quoter.quote_column_name(name) = "<#{name}>"
      def custom_quoter.quote(value) = value.to_s

      custom_compiled = ValueRecord::Arel::Compiler.compile(query, quoter: custom_quoter)
      expect(custom_compiled.sql).to eq("SELECT <users>.<id> FROM <users> WHERE <users>.<email> = $1 AND <users>.<org_id> = $2")
      expect(custom_compiled.binds).to eq(["alice@example.com", 42])
    end

    it "marks parameterized queries preparable and variable IN arrays, SqlLiteral, and inline literals non-preparable" do
      users = ValueRecord::Arel::Table.new(:users)
      bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("alice@example.com"))

      bound_query = users.from.project(users[ValueRecord::Arel.star]).where(users[:email].eq(bind))
      nil_query = users.from.project(users[:id]).where(users[:deleted_at].eq(nil))
      in_query = users.from.project(users[:id]).where(users[:id].in([bind]))
      not_in_query = users.from.project(users[:id]).where(users[:id].not_in([bind]))
      inline_literal_query = users.from.project(users[:id]).where(users[:email].eq("alice@example.com"))
      raw_sql_query = users.from.project(users[:id]).where(ValueRecord::Arel.sql("1 = 1"))

      expect(ValueRecord::Arel::Compiler.compile(bound_query)).to be_preparable
      expect(ValueRecord::Arel::Compiler.compile(nil_query)).to be_preparable
      expect(ValueRecord::Arel::Compiler.compile(in_query)).not_to be_preparable
      expect(ValueRecord::Arel::Compiler.compile(not_in_query)).not_to be_preparable
      expect(ValueRecord::Arel::Compiler.compile(inline_literal_query)).not_to be_preparable
      expect(ValueRecord::Arel::Compiler.compile(raw_sql_query)).not_to be_preparable
    end
  end

  describe "isolation and upstream headers" do
    it "compiles PostgreSQL queries cleanly in a fresh Ruby process with no Rails, pg, ::Arel, or core patches", :isolation do
      script = <<~'RUBY'
        require "value_record/arel"

        abort "Defined ::Arel" if defined?(::Arel)
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Leaked features: #{leaked.inspect}" unless leaked.empty?

        users = ValueRecord::Arel::Table.new(:users)
        bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("O'Reilly", name: :name))
        compiled = ValueRecord::Arel::Compiler.compile(users.from.project(users[:id]).where(users[:name].eq(bind)))

        expected_sql = 'SELECT "users"."id" FROM "users" WHERE "users"."name" = $1'
        abort "Unexpected SQL: #{compiled.sql}" unless compiled.sql == expected_sql
        abort "Unexpected binds: #{compiled.binds.inspect}" unless compiled.binds == ["O'Reilly"]
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
        expect(status).to be_success, stderr
      end
    end

    it "carries pinned Rails v8.1.4.1 headers on adapted files and omits them on original ValueRecord files" do
      root = File.expand_path("../..", __dir__)
      adapted = %w[
        lib/value_record/arel/collectors/bind.rb
        lib/value_record/arel/collectors/composite.rb
        lib/value_record/arel/collectors/sql_string.rb
        lib/value_record/arel/visitors/postgresql.rb
      ]
      originals = %w[
        lib/value_record/arel/bind_value.rb
        lib/value_record/arel/compiler.rb
        lib/value_record/arel/quoter.rb
      ]

      adapted.each do |relative_path|
        full_path = File.join(root, relative_path)
        source_path = relative_path.delete_prefix("lib/value_record/")
        lines = File.readlines(full_path, chomp: true).first(6)

        expect(lines[0]).to eq("# frozen_string_literal: true")
        expect(lines[1]).to eq("")
        expect(lines[2]).to eq("# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)")
        expect(lines[3]).to eq("# Source: activerecord/lib/#{source_path}")
        expect(lines[4]).to eq("# License: MIT (see THIRD_PARTY_NOTICES.md)")
        expect(lines[5]).to match(/\A# Local changes: .+/)
      end

      originals.each do |relative_path|
        full_path = File.join(root, relative_path)
        content = File.read(full_path)

        expect(content).to start_with("# frozen_string_literal: true\n")
        expect(content).not_to include("Adapted from Ruby on Rails")
      end
    end
  end
end
