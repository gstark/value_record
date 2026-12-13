# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/associations"

RSpec.describe ValueRecord::Relation::FinderMethods do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE finder_users (id integer PRIMARY KEY, code integer UNIQUE, name text);
        INSERT INTO finder_users VALUES (1, 7, 'Ada'), (2, 8, 'Bob'), (7, 9, 'Lee'), (101, 10, 'Sam');
      SQL
      example.run
    end
  end

  def model_for(table)
    model = Class.new(ValueRecord::Record).extend(ValueRecord::Querying, ValueRecord::Associations::Declarations)
    model.table_name = table
    model.adapter = @adapter
    model
  end

  let(:users) { model_for("finder_users") }

  it "applies registered handlers to direct and scoped primary key lookups" do
    builder = ValueRecord::Relation::PredicateBuilder.new(users.arel_table, users.table_metadata)
    users.predicate_builder = builder
    builder.register_handler(Integer, ->(column, value) { column.eq(value + 100) })

    expect(users.find_by(id: 1).id).to eq(101)
    expect(users.limit(1).find(1).id).to eq(101)
    expect(users.find(1).id).to eq(101)
  end

  it "keeps the captured primary key when the model changes schema caches" do
    relation = users.all
    cache = users.schema_cache
    replacement = Object.new
    replacement.define_singleton_method(:fetch) { |table, primary_key:| cache.fetch(table, primary_key: :code) }
    users.schema_cache = replacement

    expect(users.find(7).id).to eq(1)
    expect(relation.find(7).id).to eq(7)
    expect(relation.limit(1).find(7).id).to eq(7)
  end

  it "returns only the requested columns in request order" do
    scope = users.select(:name)
    rows = scope.find([2, 1])
    expect(rows).to eq([scope.find(2), scope.find(1)]).and be_frozen
    expect(rows).to all(be_instance_of(ValueRecord::Projection).and(be_frozen))
  end

  it "preserves aliases that match the primary key or the internal key" do
    expect(users.select(name: :id).find([2, 1]).map(&:to_h)).to eq([{id: "Bob"}, {id: "Ada"}])
    expect(users.select(name: :__vr_find_pk).find([1, 2]).map(&:to_h))
      .to eq([{__vr_find_pk: "Ada"}, {__vr_find_pk: "Bob"}])
  end

  it "keeps duplicate joined rows within an ordered limit and checks the SQL row count" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE finder_posts (id integer PRIMARY KEY, user_id integer);
      INSERT INTO finder_posts VALUES (1, 1), (2, 1), (3, 2);
    SQL
    stub_const("FinderPost", model_for("finder_posts"))
    users.has_many :posts, class_name: "FinderPost", foreign_key: :user_id
    scope = users.joins(:posts).order(:id)

    expect(scope.limit(2).find([1, 2]).map(&:id)).to eq([1, 1])
    expect { scope.find([1, 2]) }.to raise_error(ValueRecord::RecordNotFound, /found 3, expected 2/)
  end

  it "matches and deduplicates real keys at PostgreSQL single precision" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE finder_reals (id real PRIMARY KEY, name text);
      INSERT INTO finder_reals VALUES (0.123456789, 'first'), (0.75, 'second');
    SQL
    reals = model_for("finder_reals")
    expect(reals.find([0.123456789, 0.75, 0.12345679]).map(&:name)).to eq(%w[first second])
  end
end
