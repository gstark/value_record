# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record/relation"
require "value_record/sql_expression"
require "value_record/types"

RSpec.describe ValueRecord::SqlExpression do
  def compile(node)
    ValueRecord::Arel::Compiler.compile(node)
  end

  it "binds each positional value without inserting it into SQL" do
    expression = described_class.new("last_name = ? AND token = ?", "O'Brien", "secret-token-xyz")
    expect(expression).to be_a(ValueRecord::Arel::Nodes::BoundSqlLiteral)
    query = compile(expression)
    expect(query.sql).to eq("last_name = $1 AND token = $2")
    expect(query.binds).to eq(["O'Brien", "secret-token-xyz"])
  end

  it "binds repeated names in SQL order and preserves PostgreSQL casts" do
    expression = described_class.new(
      "first_name::text = :term OR last_name = :term OR created_at::date = :_day2",
      _day2: "2025-01-01", term: "Sam"
    )
    query = compile(expression)
    expect(query.sql).to eq("first_name::text = $1 OR last_name = $2 OR created_at::date = $3")
    expect(query.binds).to eq(["Sam", "Sam", "2025-01-01"])
  end

  it "ignores placeholder syntax in quoted text, identifiers and nested comments" do
    sql = <<~'SQL'
      "café""?:bad" = 'it''s ? :bad ; $1 %s' AND E'it\'s ?' = $$? :bad$$
      /* ? /* :bad */ $1 */ AND $tag2$; ? :bad $other$$tag2$ = :value -- ? :bad
    SQL
    query = compile(described_class.new(sql, value: "data"))
    expect(query.sql).to eq(sql.sub(":value", "$1"))
    expect(query.binds).to eq(["data"])
  end

  it "rejects mismatched, unused and mixed binds at construction without exposing values" do
    secret = "secret-token-xyz"
    [
      ["id = ?", [], {}],
      ["id = ?", [secret, secret], {}],
      ["id = :id", [], {other: secret}],
      ["id = :id", [], {id: secret, extra: secret}],
      ["id = :id OR id = ?", [secret], {id: secret}],
      ["id = :id OR id = ?", [secret], {}],
      ["id = ?", [secret], {id: secret}],
      ["TRUE", [], {id: secret}]
    ].each do |sql, positional, named|
      expect { described_class.new(sql, *positional, **named) }.to raise_error(ValueRecord::SqlExpressionError) do |error|
        expect(error).to be_a(ArgumentError)
        expect(error.message).not_to include(secret)
      end
    end
  end

  it "rejects empty, malformed or unsupported fragments before compilation" do
    [
      nil, 42, "", " \t\n", "/* empty */ -- only a comment", "a\0b",
      "active; DROP TABLE users", "active;", "id = $1", "id = $23",
      "id = %{id}", "id = %<id>s", "id = %s", "id = %d", "id = \#{id}",
      "name = 'open", 'name = "open', "name = $$open", "name = $tag$open$$",
      "/* /* inner */", "active) OR (TRUE", "(active"
    ].each do |sql|
      expect { described_class.new(sql) }.to raise_error(ValueRecord::SqlExpressionError), sql.inspect
    end
    expect { described_class.new("id = ??", 1, 2) }.to raise_error(ValueRecord::SqlExpressionError)
    expect { described_class.new("id = ?1", 1) }.to raise_error(ValueRecord::SqlExpressionError)

    sql = "id % 2 = 0 AND email LIKE '%foo%'"
    expect(compile(described_class.new(sql)).sql).to eq(sql)
  end

  it "takes a deeply frozen snapshot and binds an array as one value" do
    sql = +"email = ANY(?)"
    emails = [+"sam@example.com"]
    expression = described_class.new(sql, emails)
    named = described_class.new("email = ANY(:emails)", emails: emails)

    sql.clear
    emails.first.clear
    emails << "another"
    expect(expression).to be_frozen
    expect(expression.sql_with_placeholders).to be_frozen
    expect(expression.positional_binds).to be_frozen
    expect(named.named_binds).to be_frozen
    [expression, named].each do |node|
      query = compile(node)
      expect(query.sql).to eq("email = ANY($1)")
      expect(query.binds).to eq([["sam@example.com"]])
      expect(query.binds.first).to be_frozen
      expect(query.binds.first.first).to be_frozen
    end
  end

  it "compares SQL and binds by value and omits values from inspection" do
    node = ValueRecord::Arel::Nodes::BoundSqlLiteral
    first = node.new("email = ?", ["secret-token-xyz"], nil)
    same = node.new("email = ?", ["secret-token-xyz"], nil)
    expect(first).to eq(same)
    expect(first).to eql(same)
    expect(first.hash).to eq(same.hash)
    expect(first).not_to eq(node.new("email = ?", ["other"], nil))
    expect(first).not_to eq(node.new("bio = ?", ["secret-token-xyz"], nil))
    expect(first.inspect).not_to include("secret-token-xyz")
    named = described_class.new("email = :email", email: "secret-token-xyz")
    expect(named.inspect).not_to include("secret-token-xyz")
    expect(named).not_to eql(described_class.new("email = :email", email: "other"))
  end

  it "accepts string keyword keys without silently merging duplicate names" do
    expect(compile(described_class.new("id = :id", **{"id" => 42})).binds).to eq([42])
    expect { described_class.new("id = :id", **{"id" => 42, :id => 43}) }.to raise_error(ValueRecord::SqlExpressionError)
  end

  it "distinguishes dollar tags from unquoted identifiers and modulo from format strings" do
    sql = "total%divisor = 0 AND price$usd = ? AND $café$; :x ? $café$ <> ''"
    query = compile(described_class.new(sql, 10))
    expect(query.sql).to eq(sql.sub("= ?", "= $1"))
    expect { described_class.new("price$usd$; SELECT 1 -- $usd$") }.to raise_error(ValueRecord::SqlExpressionError)
  end

  describe "PostgreSQL execution" do
    let(:users) { ValueRecord::Arel::Table.new(:users) }

    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    def ids(query)
      TestSupport::TestDatabase.with_connection do |connection|
        connection.exec_params(query.sql, query.binds).column_values(0).map(&:to_i)
      end
    end

    it "keeps OR grouped between relation filters and inverts the whole expression" do
      expression = described_class.new("first_name = :term OR last_name = :term", term: "Lee")
      excluded = described_class.new("id = ? OR id = ?", 42, 45)
      relation = ValueRecord::Relation.new(Object, table: users)
        .where(active: true).where(expression).where.not(excluded).where(lock_version: 2)
      query = compile(users.project(users[:id]).where(relation.where_clause.ast))

      expect(query.sql).to end_with(
        'WHERE "users"."active" = $1 AND (first_name = $2 OR last_name = $3) ' \
        'AND NOT (id = $4 OR id = $5) AND "users"."lock_version" = $6'
      )
      expect(query.binds).to eq([true, "Lee", "Lee", 42, 45, 2])
      expect(ids(query)).to eq([43])
    end

    it "terminates a trailing line comment before the next predicate" do
      query = compile(users.project(users[:id])
        .where(described_class.new("active -- ? ; :hidden"))
        .where(described_class.new("id = ?", 42)))
      expect(ids(query)).to eq([42])
    end

    it "numbers parameters across outer predicates, a subquery, casts and HAVING" do
      posts = ValueRecord::Arel::Table.new(:posts)
      authors = posts.project(posts[:user_id])
        .where(described_class.new("created_at::date >= :day AND '?' <> ':day'", day: "2025-01-01"))
        .group(posts[:user_id])
        .having(described_class.new("COUNT(*) >= ?", 2))
      query = compile(users.project(users[:id])
        .where(described_class.new("active = ?", true))
        .where(users[:id].in(authors))
        .where(described_class.new("email::text = :email", email: "sam@example.com")))

      expect(query.sql).to include("active = $1", "created_at::date >= $2", "HAVING COUNT(*) >= $3", "email::text = $4")
      expect(query.binds).to eq([true, "2025-01-01", 2, "sam@example.com"])
      expect(ids(query)).to eq([42])
    end

    it "treats injection attempts as literal data for both placeholder styles" do
      payload = "' OR '1'='1"
      [
        described_class.new("last_name = ?", payload),
        described_class.new("last_name = :name", name: payload)
      ].each do |expression|
        query = compile(users.project(users[:id]).where(expression))
        expect(query.sql).to end_with("WHERE last_name = $1")
        expect(query.binds).to eq([payload])
        expect(ids(query)).to be_empty
      end
    end

    it "preserves an explicit array codec for ANY and binds each IN value separately" do
      type = ValueRecord::Types.default_registry.resolve!(:_int8)
      bind = ValueRecord::Arel::BindValue.new(name: :ids, value: [42, 43], type: type)
      predicate = described_class.new("id = ANY(?) AND id IN (?, ?)", bind, 43, 44)
      typed = ValueRecord::Arel::Compiler.compile_with_bind_values(predicate)
      expect(typed.binds).to all(be_a(ValueRecord::Arel::BindValue))
      expect(typed.binds.first).to eq(bind)
      query = compile(users.project(users[:id]).where(predicate))
      expect(query.sql).to end_with("WHERE id = ANY($1) AND id IN ($2, $3)")
      expect(query.binds).to eq(["{42,43}", 43, 44])
      expect(ids(query)).to eq([43])
    end
  end

  it "loads and compiles without pg, Rails, Active Record, Active Support or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/sql_expression"
      expression = ValueRecord::SqlExpression.new("id = ?", 42)
      abort "wrong SQL" unless ValueRecord::Arel::Compiler.compile(expression).sql == "id = $1"
      forbidden = %w[pg rails railties activerecord activesupport activemodel sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "unexpected gems: #{loaded.join(", ")}" unless loaded.empty?
      abort "unexpected constants" if defined?(PG) || defined?(Rails) || defined?(ActiveRecord) ||
        defined?(ActiveSupport) || defined?(Sequel) || defined?(::Arel)
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
