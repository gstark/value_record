# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation, "qualified predicates and quoted columns" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE users (id bigint PRIMARY KEY, manager_id bigint);
        INSERT INTO users VALUES (1, NULL), (2, 1), (3, 2);
        CREATE TEMP TABLE notes (user_id bigint);
        INSERT INTO notes VALUES (1), (NULL);
      SQL
      @connection = connection
      example.run
    end
  end

  before do
    base = Class.new(ValueRecord::Record)
    base.adapter = @adapter
    %w[User Note].each { |name| stub_const(name, Class.new(base)) }
    User.belongs_to :manager, class_name: "User"
    User.has_many :notes
  end

  it "removes only the requested schema-qualified predicate" do
    schema = @connection.exec("SELECT pg_my_temp_schema()::regnamespace::text").getvalue(0, 0)
    User.table_name = "#{schema}.users"
    scope = User.where(id: 2, manager_id: 2)
    expect(scope.unscope(where: "#{User.table_name}.manager_id").pluck(:id)).to eq([2])
  end

  it "correlates the subquery with the manager and preserves local joins" do
    stub_const("Manager", Class.new(User))
    Manager.table_name = "users"
    managers = Manager.arel_table
    notes = Note.arel_table
    base = User.joins(:manager)
    query = notes.project(notes[:user_id]).where(notes[:user_id].eq(managers[:id]))
    scope = Manager.where(managers[:id].in(query))
    expect(base.merge(scope).pluck(:id)).to eq([2])
    expect(scope.pluck(:id)).to eq([1])

    local = notes.join(managers).on(notes[:user_id].eq(managers[:manager_id])).project(notes[:user_id])
    expect(base.merge(Manager.where(managers[:id].in(local))).pluck(:id)).to eq([2])
  end

  it "checks the join key for a keyless child even with a null foreign key" do
    Note.primary_key = nil
    missing = User.where.missing(:notes)
    associated = User.left_joins(:notes).where.associated(:notes)
    expect(missing.to_sql).to end_with('WHERE "notes"."user_id" IS NULL')
    expect(associated.to_sql).to end_with('WHERE "notes"."user_id" IS NOT NULL')
    expect(missing.order(:id).pluck(:id)).to eq([2, 3])
    expect(associated.pluck(:id)).to eq([1])
  end

  it "addresses both the unaliased buyer and the nested manager by SQL name" do
    stub_const("Order", Class.new(ValueRecord::Record))
    Order.adapter = @adapter
    Order.belongs_to :buyer, class_name: "User"
    @adapter.execute("CREATE TEMP TABLE orders (id bigint PRIMARY KEY, buyer_id bigint)")
    @adapter.execute("INSERT INTO orders VALUES (10, 2), (20, 3)")
    orders = Order.joins(buyer: :manager)
    expect(orders.where(users: {id: 2}, managers_users: {id: 1}).pluck(:id)).to eq([10])
    expect(orders.where.not(users: {id: 2}).pluck(:id)).to eq([20])
  end

  def add_quoted_columns
    @adapter.execute('ALTER TABLE users ADD "first-name" text, ADD "2025_sales" integer, ADD "user name" text')
    @adapter.execute(%q(UPDATE users SET "first-name" = 'Ann', "2025_sales" = 4, "user name" = 'ann'))
  end

  it "hydrates quoted columns and exposes immutable values by name" do
    add_quoted_columns
    user = User.find(1)
    expect(user.public_send(:"first-name")).to eq("Ann").and be_frozen
    expect(user.to_h).to include("2025_sales": 4, "user name": "ann")
    expect(user[:"first-name"]).to eq("Ann")
  end

  it "quotes column symbols across query methods without extra warm schema queries" do
    add_quoted_columns
    User.table_metadata
    capture = @adapter.capture_queries(include_schema: true) do
      scope = User.where("first-name": "Ann").group(:"user name", :"2025_sales").order(:"2025_sales")
      expect(scope.select(:"user name").first[:"user name"]).to eq("ann")
      scope.pluck(:"user name", :"2025_sales")
    end
    expect(capture.schema_events).to be_empty
    expect(capture.result).to eq([["ann", 4]])
  end

  it "rejects malformed column symbols before sending SQL" do
    invalid = ["", "a\0b", "a;b", "a--b", "a/*b", "a*/b", 'a"b', "a(b)", "a\nb", "é" * 32]
    count = @adapter.count_queries(include_schema: true) do
      invalid.each do |name|
        expect { User.bind_schema([name]) }.to raise_error(ArgumentError)
        %i[select group order pluck].each do |method|
          expect { User.public_send(method, name.to_sym) }.to raise_error(ArgumentError)
        end
        expect { User.where(name.to_sym => 1) }.to raise_error(ArgumentError)
      end
    end
    expect(count).to eq(0)
  end
end
