# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "SQL injection and AST bypass defenses" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  def build_user_class(adapter:)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      self.table_name = "users"
    end
    klass.adapter = adapter
    klass
  end

  it "prevents backslash SQL injection under standard_conforming_strings = off in Quoter and Relation" do
    quoter = ValueRecord::Arel::Quoter.new
    expect(quoter.quote("alice\\")).to eq("E'alice\\\\'")
    expect(quoter.quote("O'Reilly\\")).to eq("E'O''Reilly\\\\'")
    expect(quoter.quote("O'Reilly")).to eq("'O''Reilly'")

    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = build_user_class(adapter: adapter)
      table = user_class.arel_table

      adapter.transaction do
        connection.exec("SET LOCAL standard_conforming_strings = off")

        # Direct Arel::Compiler (quoted literals) stays safe under standard_conforming_strings = off.
        raw_query = table.from.project(table[:id])
          .where(table[:first_name].eq("alice\\"))
          .where(table[:last_name].eq(" OR 1=1 --"))
        compiled_raw = ValueRecord::Arel::Compiler.compile(raw_query)
        expect(adapter.execute(compiled_raw.sql, compiled_raw.binds).rows).to eq([])

        # Relation parameterizes Arel Casted/Quoted literals as $N binds.
        relation = user_class
          .where(table[:first_name].eq("alice\\"))
          .where(table[:last_name].eq(" OR 1=1 --"))
        expect(relation.to_sql).not_to include("OR 1=1")
        expect(relation.to_a).to eq([])

        # Matches with backslash escape executes cleanly under standard_conforming_strings = off.
        matched = user_class.where(table[:email].matches("sam\\%", "\\")).to_a
        expect(matched).to eq([])
      end
    end
  end

  it "rejects NamedFunction injection, Grouping(SqlLiteral), and Table(SqlLiteral) in Relation#order with zero SQL" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = build_user_class(adapter: adapter)
      user_class.table_metadata

      bad_orders = [
        ValueRecord::Arel::Nodes::NamedFunction.new("COALESCE(id, 1); SELECT 1 --", []).asc,
        ValueRecord::Arel::Nodes::Grouping.new(ValueRecord::Arel.sql("id) DESC --")).asc,
        ValueRecord::Arel::Table.new(ValueRecord::Arel.sql("users; DROP TABLE users --"))[:id].asc,
        ValueRecord::Arel::Nodes::TableAlias.new(
          ValueRecord::Arel::Table.new(ValueRecord::Arel.sql("users --")),
          :u
        )[:id].desc,
        ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [ValueRecord::Arel::Nodes::Quoted.new(ValueRecord::Arel.sql("1"))]).asc
      ]

      queries = adapter.count_queries do
        bad_orders.each do |ordering|
          expect { user_class.order(ordering) }.to raise_error(ArgumentError)
        end
      end
      expect(queries).to eq(0)
    end
  end

  it "rejects nested SqlLiteral, unsafe NamedFunction, and Table(SqlLiteral) in Relation#where and #having with zero SQL" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = build_user_class(adapter: adapter)
      user_class.table_metadata
      table = user_class.arel_table

      bad_predicates = [
        ValueRecord::Arel::Nodes::Grouping.new(ValueRecord::Arel.sql("1=1 OR TRUE")),
        ValueRecord::Arel::Nodes::Not.new(ValueRecord::Arel.sql("1=0")),
        ValueRecord::Arel::Nodes::And.new([table[:active].eq(true), ValueRecord::Arel.sql("1=1")]),
        table[:id].eq(ValueRecord::Arel.sql("1")),
        ValueRecord::Arel::Nodes::NamedFunction.new("LOWER(id); SELECT 1 --", [table[:id]]).eq("x"),
        ValueRecord::Arel::Table.new(ValueRecord::Arel.sql("users --"))[:id].eq(1),
        table[:email].matches("%a%", ValueRecord::Arel.sql("'\\' OR 1=1 --"))
      ]

      queries = adapter.count_queries do
        bad_predicates.each do |predicate|
          expect { user_class.where(predicate) }.to raise_error(ArgumentError)
          expect { user_class.where.not(predicate) }.to raise_error(ArgumentError)
          expect { user_class.having(predicate) }.to raise_error(ArgumentError)
        end
      end
      expect(queries).to eq(0)
    end
  end
end
