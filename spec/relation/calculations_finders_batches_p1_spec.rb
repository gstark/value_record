# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Calculations, FinderMethods, and Batches edge cases (P1 #28-#32, #42)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  let(:users) do
    adapter = @adapter
    Class.new(ValueRecord::Record) do
      table_name :users
      self.adapter = adapter
    end
  end

  it "counts aliased SqlExpression projections and wildcard distinct limits cleanly (P1 #28)" do
    expr = ValueRecord::SqlExpression.new("id AS user_id")
    expect(users.select(expr).count).to eq(users.count)
    expect(users.select(expr).distinct.limit(2).count).to eq(2)
    expect(users.select(ValueRecord::SqlExpression.new("bio AS user_bio")).count).to eq(users.where.not(bio: nil).count)
    expect(users.group(:company_id).select(expr).count).to eq(users.group(:company_id).count)
    expect(users.select(users.arel_table[ValueRecord::Arel.star]).distinct.limit(2).count).to eq(2)
  end

  it "preserves DISTINCT before LIMIT/OFFSET in ungrouped aggregates (P1 #29)" do
    @connection.exec("CREATE TEMP TABLE dup_vals (id serial PRIMARY KEY, val integer NOT NULL)")
    @connection.exec("INSERT INTO dup_vals (val) VALUES (10), (10), (20), (30)")

    adapter = @adapter
    model = Class.new(ValueRecord::Record) do
      table_name :dup_vals
      self.adapter = adapter
    end

    # First 2 distinct ordered values are 10 and 20 -> sum = 30 (not 10 from [10, 10])
    expect(model.distinct.order(:val).limit(2).sum(:val)).to eq(30)
    expect(model.distinct.order(val: :desc).limit(2).sum(:val)).to eq(50)
    expect(model.distinct.order(:val).offset(1).limit(2).sum(:val)).to eq(50)
  end

  it "raises RecordNotFound instead of silently compacting nil in multi-key find (P1 #30)" do
    expect { users.find([42, nil]) }.to raise_error(ValueRecord::RecordNotFound)
    expect { users.find(42, nil) }.to raise_error(ValueRecord::RecordNotFound)
    expect { users.find([nil, nil]) }.to raise_error(ValueRecord::RecordNotFound)
  end

  it "applies SQL WHERE filters before limit/offset in multi-key find (P1 #31)" do
    # User 44 is inactive; 42 and 43 are active.
    found = users.where(active: true).limit(2).find([44, 42, 43])
    expect(found.map(&:id)).to eq([42, 43])

    offset_found = users.where(active: true).offset(1).limit(1).find([44, 42, 43])
    expect(offset_found.map(&:id)).to eq([43])
  end

  it "accepts valid UUID and scalar string primary keys in exists? while rejecting raw SQL (P1 #32)" do
    @connection.exec("CREATE TEMP TABLE uuid_items (id uuid PRIMARY KEY, label text)")
    uuid = "550e8400-e29b-41d4-a716-446655440000"
    missing_uuid = "550e8400-e29b-41d4-a716-446655440001"
    @connection.exec_params("INSERT INTO uuid_items (id, label) VALUES ($1, $2)", [uuid, "alpha"])

    adapter = @adapter
    uuid_model = Class.new(ValueRecord::Record) do
      table_name :uuid_items
      self.adapter = adapter
    end

    expect(uuid_model.exists?(uuid)).to be(true)
    expect(uuid_model.exists?(missing_uuid)).to be(false)

    # Raw SQL strings are still rejected with 0 queries
    queries = @adapter.count_queries(include_schema: true) do
      expect { uuid_model.exists?("id = '550e8400-e29b-41d4-a716-446655440000'") }.to raise_error(ArgumentError)
      expect { users.exists?("1 = 1") }.to raise_error(ArgumentError)
    end
    expect(queries).to eq(0)
  end

  it "rejects group, having, and non-distinct has_many joins before SQL in find_each/find_in_batches (P1 #42)" do
    adapter = @adapter
    post_class = Class.new(ValueRecord::Record) do
      table_name :posts
      self.adapter = adapter
    end
    company_class = Class.new(ValueRecord::Record) do
      table_name :companies
      self.adapter = adapter
    end
    stub_const("P1BatchPost", post_class)
    stub_const("P1BatchCompany", company_class)

    user_class = Class.new(ValueRecord::Record) do
      table_name :users
      self.adapter = adapter
      has_many :posts, class_name: "P1BatchPost", foreign_key: :user_id
      belongs_to :company, class_name: "P1BatchCompany", foreign_key: :company_id
    end

    queries = @adapter.count_queries(include_schema: true) do
      %i[find_each find_in_batches].each do |method|
        expect { user_class.group(:company_id).public_send(method) }.to raise_error(ArgumentError, /group/i)
        expect { user_class.group(:company_id).having(ValueRecord::SqlExpression.new("COUNT(*) > 0")).public_send(method) }
          .to raise_error(ArgumentError, /group/i)
        expect { user_class.joins(:posts).public_send(method) }.to raise_error(ArgumentError, /has_many/i)
      end
    end
    expect(queries).to eq(0)

    # belongs_to joins and distinct has_many joins remain allowed and visit every matching row cleanly
    expect(user_class.joins(:company).find_each(batch_size: 2).map(&:id)).to eq(
      user_class.joins(:company).order(:id).pluck(:id)
    )
    expect(user_class.joins(:posts).distinct.find_each(batch_size: 2).map(&:id)).to eq(
      user_class.joins(:posts).distinct.order(:id).pluck(:id)
    )
  end
end
