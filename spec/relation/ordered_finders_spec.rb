# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/sql_expression"

RSpec.describe ValueRecord::Relation::FinderMethods do
  before(:context) do
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
  end

  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  let(:users) do
    model = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      def self.name
        "User"
      end
    end
    model.adapter = @adapter
    model
  end

  it "finds multiple keys in request order with one query and freezes the result" do
    capture = @adapter.capture_queries { users.find(46, 42, 44) }
    expect(capture.application_events.size).to eq(1)
    expect(capture.result).to be_frozen
    expect(capture.result).to all(be_instance_of(users).and(be_frozen))
    expect(capture.result.map(&:id)).to eq([46, 42, 44])
    expect(users.find([46, 42, 44])).to eq(capture.result).and be_frozen
    expect(users.find([42])).to eq([users.find(42)]).and be_frozen
  end

  it "deduplicates keys after casting and keeps the first position of each key" do
    capture = @adapter.capture_queries { users.find(["046", 42, 46, "42"]) }
    expect(capture.result.map(&:id)).to eq([46, 42])
    expect(capture.application_events.first.bind_count).to eq(2)
    expect(users.find(42, 42)).to eq([users.find(42)]).and be_frozen
    expect(users.find([42, 42])).to eq([users.find(42)]).and be_frozen
  end

  it "reports missing and filtered keys with counts and metadata without exposing the keys" do
    expect { users.find(42, 999) }.to raise_error(ValueRecord::RecordNotFound) do |error|
      expect(error).to have_attributes(model: "User", primary_key: :id, id: [42, 999])
      expect(error.message).to include("found 1", "expected 2")
      expect(error.message).not_to include("999")
    end
    expect { users.where(active: true).find([42, 44]) }.to raise_error(ValueRecord::RecordNotFound)
    expect { users.none.find([42, 43]) }.to raise_error(ValueRecord::RecordNotFound)
    users.primary_key = :email
    expect { users.find(["sam@example.com", "secret@example.com"]) }.to raise_error(ValueRecord::RecordNotFound) do |error|
      expect(error.primary_key).to eq(:email)
      expect(error.message).not_to include("example.com")
    end
  end

  it "applies offset and limit to request order or to the explicit database order" do
    ids = [46, 42, 44, 43]
    expect(users.limit(2).offset(1).find(ids).map(&:id)).to eq([42, 44])
    expect(users.where(active: true).limit(2).find(ids).map(&:id)).to eq([46, 42])
    expect(users.order(:id).limit(2).offset(1).find(ids).map(&:id)).to eq([43, 44])
    [[users.all, 43], [users.order(:id), 46]].each do |relation, last_id|
      expect(relation.limit(3).offset(3).find(ids).map(&:id)).to eq([last_id])
      expect(relation.offset(4).find(ids)).to eq([]).and be_frozen
      expect(relation.offset(5).find(ids)).to eq([]).and be_frozen
      expect(relation.limit(0).find(ids)).to eq([]).and be_frozen
    end
  end

  it "handles an empty list and rejects record arguments without even fetching schema" do
    sam = Class.new(ValueRecord::Record).tap { |model| model.fields :id }.new(id: 42)
    queries = @adapter.count_queries(include_schema: true) do
      expect(users.find([])).to eq([]).and be_frozen
      expect { users.find(43, sam) }.to raise_error(ArgumentError, /Record/)
      expect { users.find([sam, 43]) }.to raise_error(ArgumentError, /Record/)
      users.primary_key = false
      expect { users.find([42]) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
      expect { users.find(42, 43) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    end
    expect(queries).to eq(0)
  end

  it "matches partial projections to request order without exposing unselected keys" do
    rows = users.select(:email).find([44, 42])
    expect(rows).to eq([users.select(:email).find(44), users.select(:email).find(42)])
    expect(rows.map { |row| row.to_h.keys }).to eq([[:email], [:email]])
    expect(users.select(:id).order(:id).find(44, 42).map(&:id)).to eq([42, 44])
  end

  it "reverses the query for last and returns the selected rows in the original order" do
    single = @adapter.capture_queries { users.last }
    expect(single.result).to be_instance_of(users).and be_frozen
    expect(single.result.id).to eq(46)
    expect(single.application_events.map(&:sql)).to eq(['SELECT "users".* FROM "users" ORDER BY "users"."id" DESC LIMIT 1'])
    expect(users.last(2).map(&:id)).to eq([45, 46])

    batch = @adapter.capture_queries { users.where(active: true).order(id: :desc).last(2) }
    expect(batch.result).to be_frozen
    expect(batch.result.map(&:id)).to eq([43, 42])
    expect(batch.application_events.size).to eq(1)
    expect(batch.application_events.first.sql).to end_with('ORDER BY "users"."id" ASC LIMIT 2')
  end

  it "takes first and last from the original window when a scope sets a limit or offset" do
    expect(users.limit(2).last.id).to eq(43)
    expect(users.order(:id).offset(1).limit(2).last.id).to eq(44)
    ordered = users.order(id: :desc)
    [ordered.limit(2), ordered.offset(2), ordered.offset(1).limit(2), ordered.limit(0)].each do |scope|
      rows = scope.to_a
      expect(scope.last).to eq(rows.last)
      [1, 2, 3].each do |count|
        expect(scope.last(count)).to eq(rows.last(count)).and be_frozen
        expect(scope.first(count)).to eq(rows.first(count)).and be_frozen
      end
    end
  end

  it "takes rows without implicit order and respects explicit order, offset and the smaller limit" do
    single = @adapter.capture_queries { users.take }
    expect(single.application_events.map(&:sql)).to eq(['SELECT "users".* FROM "users" LIMIT 1'])
    expect(single.result).to be_instance_of(users).and be_frozen
    batch = @adapter.capture_queries { users.take(2) }
    expect(batch.application_events.map(&:sql)).to eq(['SELECT "users".* FROM "users" LIMIT 2'])
    expect(batch.result).to be_frozen
    expect(batch.result.size).to eq(2)
    scope = users.order(id: :desc).offset(1).limit(2)
    expect(scope.take.id).to eq(45)
    expect(scope.take(3).map(&:id)).to eq([45, 44])
    expect(scope.take(1).map(&:id)).to eq([45])
    expect(users.limit(0).take).to be_nil
    expect(users.limit(0).take(2)).to eq([]).and be_frozen
  end

  it "rejects invalid counts and returns frozen empty batches for zero without SQL" do
    queries = @adapter.count_queries(include_schema: true) do
      [:take, :last].each do |method|
        [-1, 1.5, "2", true, nil].each do |count|
          expect { users.limit(1).public_send(method, count) }.to raise_error(ArgumentError)
        end
        expect(users.public_send(method, 0)).to eq([]).and be_frozen
      end
    end
    expect(queries).to eq(0)
  end

  it "raises on missing rows only for the bang methods and permits keyless reads with explicit order" do
    expect(users.last!.id).to eq(46)
    expect(users.take!).to be_instance_of(users)
    missing = users.where(email: "missing@example.com")
    expect(missing.last).to be_nil
    expect(missing.take).to be_nil
    expect(missing.last(2)).to eq([]).and be_frozen
    expect(missing.take(2)).to eq([]).and be_frozen
    [:last!, :take!].each do |method|
      expect { missing.public_send(method) }.to raise_error(ValueRecord::RecordNotFound) do |error|
        expect(error.model).to eq("User")
        expect(error.message).not_to include("missing@example.com")
      end
    end

    users.primary_key = false
    expect { users.last }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    expect { users.limit(1).last(1) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    expect(users.order(:id).last!.id).to eq(46)
    expect(users.order(:id).last(2).map(&:id)).to eq([45, 46])
    expect(users.take).to be_instance_of(users)
    expect(users.take(2).size).to eq(2)
  end

  it "checks existence with a constant projection, no implicit schema fetch and no row mapping" do
    expect(ValueRecord::RowMapper).not_to receive(:new)
    expect(ValueRecord::Projection).not_to receive(:new)
    expect(users).not_to receive(:instantiate_snapshot)
    capture = @adapter.capture_queries(include_schema: true) { users.exists? }
    expect(capture.result).to be(true)
    expect(capture.schema_events).to be_empty
    expect(capture.application_events.map(&:sql)).to eq(['SELECT 1 AS one FROM "users" LIMIT 1'])
    expect(capture.application_events.first.category).to eq(:select)

    scope = users.select(:email).where(active: true).order(:id).limit(3)
    original_sql = scope.to_sql
    filtered = @adapter.capture_queries { scope.exists? }
    expect(filtered.result).to be(true)
    expect(filtered.application_events.map(&:sql)).to eq(['SELECT 1 AS one FROM "users" WHERE "users"."active" = $1 LIMIT 1'])
    expect(scope.to_sql).to eq(original_sql)
    expect(users.where(id: 999).exists?).to be(false)
  end

  it "keeps order and offset and applies distinct before skipping rows" do
    scope = users.order(id: :desc).offset(4)
    capture = @adapter.capture_queries { scope.exists? }
    expect(capture.result).to be(true)
    expect(capture.application_events.map(&:sql)).to eq(['SELECT 1 AS one FROM "users" ORDER BY "users"."id" DESC LIMIT 1 OFFSET 4'])
    expect(scope.offset(5).exists?).to be(false)

    flags = users.select(:active).distinct.order(:active)
    expect(flags.exists?).to be(true)
    expect(flags.offset(1).exists?).to be(true)
    expect(flags.offset(2).exists?).to be(false)
  end

  it "skips all SQL for null scopes, zero limits and false or nil existence conditions" do
    queries = @adapter.count_queries(include_schema: true) do
      expect(users.none.exists?).to be(false)
      expect(users.none.exists?(42)).to be(false)
      expect(users.limit(0).exists?).to be(false)
      expect(users.limit(0).exists?(email: "sam@example.com")).to be(false)
      expect(users.exists?(false)).to be(false)
      expect(users.exists?(nil)).to be(false)
    end
    expect(queries).to eq(0)
  end

  it "combines the scope with a scalar key, a hash or a bound SQL expression" do
    expect(users.exists?(42)).to be(true)
    expect(users.exists?(999)).to be(false)
    active = users.where(active: true)
    expect(active.exists?(44)).to be(false)
    expect(active.exists?({})).to be(true)
    expect(active.exists?(email: "sam@example.com")).to be(true)
    expect(active.exists?(email: "lee@example.com")).to be(false)
    expression = ValueRecord::SqlExpression.new("email = ?", "lee@example.com")
    expect(users.exists?(expression)).to be(true)
    expect(active.exists?(expression)).to be(false)
    users.primary_key = false
    expect { users.exists?(42) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    expect(users.exists?(id: 42)).to be(true)
  end

  it "rejects raw SQL, lists and record instances before querying" do
    sam = Class.new(ValueRecord::Record).tap { |model| model.fields :id }.new(id: 42)
    queries = @adapter.count_queries(include_schema: true) do
      ["id = 42", ValueRecord::Arel.sql("TRUE"), [42, 43], sam].each do |condition|
        expect { users.exists?(condition) }.to raise_error(ArgumentError)
      end
    end
    expect(queries).to eq(0)
  end

  it "uses a custom executor with a one-row limit and skips it on none" do
    calls = []
    users.adapter = nil
    users.query_executor = ->(relation) {
      calls << relation.to_sql
      (calls.size == 1) ? [:row] : []
    }
    expect(users.exists?(42)).to be(true)
    expect(users.exists?).to be(false)
    expect(users.none.exists?).to be(false)
    expect(calls).to eq([
      'SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1',
      'SELECT "users".* FROM "users" LIMIT 1'
    ])
  end

  it "answers any?, none? and empty? without mapping records when no block is given" do
    expect(ValueRecord::RowMapper).not_to receive(:new)
    expect(users.any?).to be(true)
    expect(users.none?).to be(false)
    expect(users.empty?).to be(false)
    missing = users.where(id: 999)
    expect(missing.any?).to be(false)
    expect(missing.none?).to be(true)
    expect(missing.empty?).to be(true)
    queries = @adapter.count_queries do
      expect(users.none.any?).to be(false)
      expect(users.none.none?).to be(true)
      expect(users.limit(0).empty?).to be(true)
    end
    expect(queries).to eq(0)
  end

  it "passes scoped records to any? and none? blocks and skips enumeration on none" do
    expect(users.any? { |user| user.id > 46 }).to be(false)
    expect(users.none? { |user| user.id > 46 }).to be(true)
    active = users.where(active: true)
    expect(active.any? { |user| user.id == 46 }).to be(true)
    expect(active.none? { |user| user.id == 44 }).to be(true)
    expect(active.none?(&:active)).to be(false)
    queries = @adapter.count_queries do
      expect(users.none.any? { raise "unexpected row" }).to be(false)
      expect(users.none.none? { raise "unexpected row" }).to be(true)
    end
    expect(queries).to eq(0)
  end

  it "binds each requested key separately with a schema-free executor" do
    users.adapter = nil
    users.fields :id
    rows = [users.new(id: 42), users.new(id: 43)]
    users.query_executor = ->(relation) {
      expect(relation.to_sql).to end_with('WHERE "users"."id" IN ($1, $2)')
      expect(relation.compiled_query.binds).to eq([43, 42])
      rows
    }
    expect(users.find(43, 42)).to eq(rows.reverse).and be_frozen
  end
end
