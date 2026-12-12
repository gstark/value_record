# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/arel"

RSpec.describe ValueRecord::Arel::WriteCompiler do
  let(:users) { ValueRecord::Arel::Table.new(:users) }

  it "inserts default values with optional returning columns" do
    query = described_class.compile_insert(table: :users)
    expect(query.sql).to eq('INSERT INTO "users" DEFAULT VALUES')
    expect(query.binds).to eq([])
    expect(query).to be_frozen
    expect(query.sql).to be_frozen
    expect(query.binds).to be_frozen

    expect(described_class.compile_insert(table: users, values: [], returning: [])).to eq(query)
    [:*, "*"].each do |star|
      expect(described_class.compile_insert(table: users, returning: star).sql).to eq(
        'INSERT INTO "users" DEFAULT VALUES RETURNING *'
      )
    end
    expect(described_class.compile_insert(table: "users", values: {}, returning: [:id, :created_at]).sql).to eq(
      'INSERT INTO "users" DEFAULT VALUES RETURNING "id", "created_at"'
    )
  end

  it "quotes insert identifiers and binds every value in column order" do
    values = {"name" => "O'Reilly 日本語", 'odd"column' => "'); DROP TABLE users; -- $1", :email => nil, :active => false}
    query = described_class.compile_insert(table: "audit.events", values: values, returning: [:id, 'odd"column'])

    expect(query.sql).to eq(
      'INSERT INTO "audit"."events" ("name", "odd""column", "email", "active") ' \
      'VALUES ($1, $2, $3, $4) RETURNING "id", "odd""column"'
    )
    expect(query.binds).to eq(values.values)
  end

  it "binds multiple insert rows in order and keeps cloned rows independent" do
    manager = ValueRecord::Arel::InsertManager.new.into(users)
    manager.columns.concat([users[:id], users[:name]])
    manager.values = manager.create_values_list([[1, "David"], [2, "Kir"]])
    copy = manager.clone.returning(users[:id])
    copy.ast.values.rows.last[1] = nil

    query = ValueRecord::Arel::Compiler.compile(copy)
    expect(query.sql).to eq('INSERT INTO "users" ("id", "name") VALUES ($1, $2), ($3, $4) RETURNING "id"')
    expect(query.binds).to eq([1, "David", 2, nil])
    expect(ValueRecord::Arel::Compiler.compile(manager).binds).to eq([1, "David", 2, "Kir"])
  end

  it "binds a nil assignment and a second changed column before the primary key" do
    query = described_class.compile_update(
      table: users,
      assignments: [[:email, nil], [:first_name, "O'Brien"]],
      where: {id: 42},
      returning: :*
    )

    expect(query.sql).to eq('UPDATE "users" SET "email" = $1, "first_name" = $2 WHERE "users"."id" = $3 RETURNING *')
    expect(query.binds).to eq([nil, "O'Brien", 42])
  end

  it "uses IS NULL without consuming a bind and serializes assignment and lock values" do
    number = Object.new
    def number.serialize(value) = Integer(value)

    query = described_class.new.compile_update(
      table: :users, assignments: {lock_version: "2", active: false},
      where: {id: 42, email: nil, lock_version: "1"}, types: {lock_version: number},
      returning: [:id, :lock_version]
    )

    expect(query.sql).to eq(
      'UPDATE "users" SET "lock_version" = $1, "active" = $2 ' \
      'WHERE "users"."id" = $3 AND "users"."email" IS NULL AND "users"."lock_version" = $4 ' \
      'RETURNING "id", "lock_version"'
    )
    expect(query.binds).to eq([2, false, 42, 1])
  end

  it "rejects missing or empty assignments before attempting to compile an update" do
    [nil, {}, []].each do |assignments|
      expect { described_class.compile_update(table: users, assignments: assignments, where: {id: 42}) }
        .to raise_error(ArgumentError, "UPDATE requires at least one column assignment")
    end
  end

  it "rejects an empty update manager before writing to the SQL collector" do
    manager = ValueRecord::Arel::UpdateManager.new.table(users).set([]).where(users[:id].eq(42))
    collector = ValueRecord::Arel::Collectors::SQLString.new
    visitor = ValueRecord::Arel::Visitors::PostgreSQL.new(ValueRecord::Arel::Quoter.new)

    expect { visitor.accept(manager.ast, collector) }.to raise_error(ArgumentError, /at least one column assignment/)
    expect(collector.value).to eq("")
  end

  it "binds values in a predicate tree without changing the original predicate" do
    predicate = users[:name].eq("O'Brien").or(users[:id].in([2, 3]))
    query = described_class.compile_update(table: users, assignments: {active: true}, where: predicate)

    expect(query.sql).to eq('UPDATE "users" SET "active" = $1 WHERE ("users"."name" = $2 OR "users"."id" IN ($3, $4))')
    expect(query.binds).to eq([true, "O'Brien", 2, 3])
    expect(ValueRecord::Arel::Compiler.compile(predicate).binds).to be_empty
  end

  it "deletes by primary key with optional returning columns" do
    query = described_class.compile_delete(table: users, where: {id: 42}, returning: [:id])
    expect(query.sql).to eq('DELETE FROM "users" WHERE "users"."id" = $1 RETURNING "id"')
    expect(query.binds).to eq([42])
    expect(described_class.compile_delete(table: :users).sql).to eq('DELETE FROM "users"')
  end

  it "deletes with mixed bound and literal predicates in traversal order" do
    bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(42))
    predicates = [users[:id].eq(bind), users[:email].eq(nil), users[:name].eq("O'Brien")]
    query = described_class.compile_delete(table: users, where: predicates, returning: "*")

    expect(query.sql).to eq(
      'DELETE FROM "users" WHERE "users"."id" = $1 AND "users"."email" IS NULL AND "users"."name" = $2 RETURNING *'
    )
    expect(query.binds).to eq([42, "O'Brien"])
  end

  it "returns generated defaults, changed values and the deleted id through the PostgreSQL adapter" do
    TestSupport::TestDatabase.ensure_database!
    TestSupport::TestDatabase.connect do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE accounts (
          id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
          name text,
          active boolean NOT NULL DEFAULT true,
          created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
        )
      SQL

      insert = described_class.compile_insert(table: :accounts, returning: :*)
      row = adapter.execute(insert.sql, insert.binds).hashes.fetch(0)
      expect(row).to include("id" => 1, "active" => true, "created_at" => a_string_matching(/\A\d{4}-\d{2}-\d{2}/))

      id = row.fetch("id")
      update = described_class.compile_update(
        table: :accounts, assignments: {name: "O'Brien 日本語", active: false}, where: {id: id}, returning: :*
      )
      expect(adapter.execute(update.sql, update.binds).hashes).to eq([row.merge("name" => "O'Brien 日本語", "active" => false)])

      delete = described_class.compile_delete(table: :accounts, where: {id: id}, returning: [:id])
      expect(adapter.execute(delete.sql, delete.binds).hashes).to eq([{"id" => id}])
      expect(adapter.execute(delete.sql, delete.binds)).to be_empty
    end
  end

  it "binds literal strings as data in write values and predicate operands" do
    value = ValueRecord::Arel.sql("now()")
    query = described_class.compile_update(table: users, assignments: {name: value}, where: users[:email].eq(value))

    expect(query.sql).to eq('UPDATE "users" SET "name" = $1 WHERE "users"."email" = $2')
    expect(query.binds).to eq([value, value])
  end

  it "rejects raw SQL in place of an insert values list" do
    manager = ValueRecord::Arel::InsertManager.new(users)
    manager.values = ValueRecord::Arel.sql("VALUES ('unbound')")

    expect { ValueRecord::Arel::Compiler.compile(manager) }.to raise_error(ArgumentError, /ValuesList/)
  end

  it "keeps write targets and returning columns separate from values with a custom quoter" do
    quoter = Object.new
    def quoter.quote_table_name(name) = "[#{name}]"
    def quoter.quote_column_name(name) = "[#{name}]"

    query = described_class.compile_insert(table: :users, values: [["name", "Sam"]], returning: :*, quoter: quoter)
    expect(query.sql).to eq("INSERT INTO [users] ([name]) VALUES ($1) RETURNING *")
    expect(query.binds).to eq(["Sam"])
  end

  it "keeps assignments, predicates and returning columns independent across manager copies" do
    update = ValueRecord::Arel::UpdateManager.new.table(users).set([[users[:email], nil]])
    delete = ValueRecord::Arel::DeleteManager.new.from(users)
    [update, delete].each do |manager|
      manager.where(users[:id].eq(42)).returning(users[:id])
      copy = manager.clone
      expect(copy.ast).to eql(manager.ast)
      expect(copy.ast.hash).to eq(manager.ast.hash)

      copy.ast.wheres.first.left.name = "other_id"
      copy.ast.returning.first.name = "other_id"
      expect(ValueRecord::Arel::Compiler.compile(manager).sql).not_to include("other_id")
    end

    update.clone.ast.values.first.left.attribute.name = "other_email"
    query = ValueRecord::Arel::Compiler.compile(update)
    expect(query.sql).to eq('UPDATE "users" SET "email" = $1 WHERE "users"."id" = $2 RETURNING "id"')
    expect(query.binds).to eq([nil, 42])
  end

  it "does not silently drop row limits from a write" do
    update = ValueRecord::Arel::UpdateManager.new(users).set([[users[:email], nil]])
    delete = ValueRecord::Arel::DeleteManager.new(users)
    [update, delete].each do |manager|
      manager.ast.limit = ValueRecord::Arel::Nodes::Limit.new(1)
      expect { ValueRecord::Arel::Compiler.compile(manager) }.to raise_error(ArgumentError, /LIMIT/)
    end
  end

  it "handles unboundable values, nil BindValues, and SqlLiteral values in direct hash where clauses" do
    bounded = Object.new
    def bounded.unboundable?(value) = (value == :out_of_range) ? 1 : false

    nil_bind = ValueRecord::Arel::BindValue.wrap(nil, name: :deleted_at)
    sql_val = ValueRecord::Arel.sql("now()")

    update = described_class.compile_update(
      table: :users,
      assignments: {email: nil_bind, note: sql_val},
      where: {id: :out_of_range, deleted_at: nil_bind, note: sql_val},
      types: {id: bounded},
      returning: :*
    )
    expect(update.sql).to eq(
      'UPDATE "users" SET "email" = $1, "note" = $2 ' \
      'WHERE 1=0 AND "users"."deleted_at" IS NULL AND "users"."note" = $3 RETURNING *'
    )
    expect(update.binds).to eq([nil, sql_val, sql_val])

    unboundable_bind = ValueRecord::Arel::BindValue.wrap(:out_of_range, name: :id, type: bounded)
    delete = described_class.compile_delete(
      table: :users,
      where: {id: unboundable_bind}
    )
    expect(delete.sql).to eq('DELETE FROM "users" WHERE 1=0')
    expect(delete.binds).to eq([])
  end
end
