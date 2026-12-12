# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "OR precedence inside AND, WHERE and HAVING" do
  let(:visitor) { ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new) }
  let(:users) { ValueRecord::Arel::Table.new("users") }
  let(:nodes) { ValueRecord::Arel::Nodes }

  describe "Arel compilation" do
    it "parenthesizes an ungrouped Or joined by And" do
      node = nodes::And.new([nodes::Or.new([users[:a].eq(1), users[:a].eq(2)]), users[:b].eq(3)])

      expect(visitor.compile(node)).to eq('("users"."a" = 1 OR "users"."a" = 2) AND "users"."b" = 3')
    end

    it "does not double-parenthesize an Or that is already grouped" do
      grouped = nodes::Grouping.new(nodes::Or.new([users[:a].eq(1), users[:a].eq(2)]))
      node = nodes::And.new([users[:b].eq(3), grouped])

      expect(visitor.compile(node)).to eq('"users"."b" = 3 AND ("users"."a" = 1 OR "users"."a" = 2)')
    end

    it "parenthesizes Node#or followed by #and and an Or built by create_or followed by #and" do
      chained = users[:a].eq(1).or(users[:a].eq(2)).and(users[:b].eq(3))
      factory = ValueRecord::Arel::Table.new("users").create_or([users[:a].eq(1), users[:a].eq(2)]).and(users[:b].eq(3))
      expected = '("users"."a" = 1 OR "users"."a" = 2) AND "users"."b" = 3'

      expect(visitor.compile(chained)).to eq(expected)
      expect(visitor.compile(factory)).to eq(expected)
    end

    it "parenthesizes an Or nested inside an Or joined by And" do
      inner = nodes::Or.new([users[:a].eq(1), nodes::And.new([nodes::Or.new([users[:c].eq(5), users[:c].eq(6)]), users[:d].eq(7)])])
      node = nodes::And.new([inner, users[:b].eq(3)])

      expect(visitor.compile(node)).to eq(
        '("users"."a" = 1 OR ("users"."c" = 5 OR "users"."c" = 6) AND "users"."d" = 7) AND "users"."b" = 3'
      )
    end

    it "leaves a lone Or in a SELECT WHERE without extra parentheses" do
      manager = ValueRecord::Arel::SelectManager.new(users).project(users[:id])
      manager.where(nodes::Or.new([users[:a].eq(1), users[:a].eq(2)]))

      expect(manager.to_sql(visitor)).to eq('SELECT "users"."id" FROM "users" WHERE "users"."a" = 1 OR "users"."a" = 2')
    end

    it "parenthesizes an Or among several SELECT WHERE and HAVING nodes" do
      manager = ValueRecord::Arel::SelectManager.new(users).project(users[:id])
      manager.where(nodes::Or.new([users[:a].eq(1), users[:a].eq(2)])).where(users[:b].eq(3))
      manager.group(users[:b])
      manager.having(nodes::Or.new([users[:id].count.eq(1), users[:id].count.eq(2)])).having(users[:b].eq(3))

      expect(manager.to_sql(visitor)).to eq(
        'SELECT "users"."id" FROM "users" ' \
        'WHERE ("users"."a" = 1 OR "users"."a" = 2) AND "users"."b" = 3 ' \
        'GROUP BY "users"."b" ' \
        'HAVING (COUNT("users"."id") = 1 OR COUNT("users"."id") = 2) AND "users"."b" = 3'
      )
    end
  end

  describe "live PostgreSQL relations" do
    before(:context) { TestSupport::TestDatabase.setup! }
    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        connection.exec("BEGIN")
        TestSupport::Fixtures.seed!(connection)
        @connection = connection
        @adapter = ValueRecord::Adapter.from_connection(connection)
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    def model(table)
      Class.new(ValueRecord::Record).tap do |klass|
        klass.table_name = table
        klass.adapter = @adapter
      end
    end

    def ids(table)
      @connection.exec("SELECT id FROM #{table} ORDER BY id").map { |row| row["id"].to_i }
    end

    let(:user_model) { model(:users) }
    let(:post_model) { model(:posts) }
    let(:user_table) { user_model.arel_table }
    let(:post_table) { post_model.arel_table }

    # Company 2 holds a second "Alex"; without grouping it matches the first OR branch.
    def alex_or_sam
      nodes::Or.new([user_table[:first_name].eq("Alex"), user_table[:first_name].eq("Sam")])
    end

    it "keeps WHERE Or scoped to the tenant in SELECT" do
      scope = user_model.where(alex_or_sam).where(company_id: 1)

      expect(scope.compiled_query.sql).to eq(
        'SELECT "users".* FROM "users" WHERE ("users"."first_name" = $1 OR "users"."first_name" = $2) ' \
        'AND "users"."company_id" = $3'
      )
      expect(scope.order(:id).pluck(:id)).to eq([42, 43])
    end

    it "keeps HAVING Or scoped to the tenant" do
      count = user_table[:id].count
      scope = user_model.group(:company_id).having(nodes::Or.new([count.eq(1), count.eq(2)])).having(company_id: 1)

      expect(scope.compiled_query.sql).to eq(
        'SELECT "users".* FROM "users" GROUP BY "users"."company_id" ' \
        'HAVING (COUNT("users"."id") = $1 OR COUNT("users"."id") = $2) AND "users"."company_id" = $3'
      )
      expect(scope.count).to eq({1 => 2})
    end

    it "keeps update_all scoped to the tenant" do
      updated = user_model.where(alex_or_sam).where(company_id: 1).update_all(bio: "Scoped")

      expect(updated).to eq(2)
      bios = @connection.exec("SELECT id, bio FROM users ORDER BY id").to_h { |row| [row["id"].to_i, row["bio"]] }
      expect(bios).to eq(42 => "Scoped", 43 => "Scoped", 44 => "Designer", 45 => "Illustrator", 46 => nil)
    end

    it "keeps delete_all scoped to the tenant" do
      news_or_notes = nodes::Or.new([post_table[:title].eq("News"), post_table[:title].eq("Notes")])
      deleted = post_model.where(news_or_notes).where(user_id: 42).delete_all

      expect(deleted).to eq(1)
      expect(ids(:posts)).to eq([2, 3, 4])
    end
  end
end
