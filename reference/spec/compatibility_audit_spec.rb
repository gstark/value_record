# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "value_record"

RSpec.describe "ValueRecord compatibility boundaries" do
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

  before do
    stub_const("User", Class.new(ValueRecord::Record))
    stub_const("Company", Class.new(ValueRecord::Record))
    User.adapter = Company.adapter = @adapter
    User.belongs_to :company
  end

  def without_sql(&block)
    capture = @adapter.capture_queries(include_schema: true, include_transactions: true, &block)
    expect(capture.events).to be_empty
  end

  it "rejects instance persistence and reload on a stored snapshot" do
    user = User.find(42)
    without_sql do
      %i[save save! update destroy reload].each do |method|
        expect { user.public_send(method) }.to raise_error(NoMethodError) { |error| expect(error.name).to eq(method) }
      end
    end
  end

  it "has no lifecycle hooks, validations, ambient scopes or references" do
    without_sql do
      %i[before_save after_save validates default_scope current_scope references].each do |method|
        expect { User.public_send(method) }.to raise_error(NoMethodError) { |error| expect(error.name).to eq(method) }
      end
      expect { User.includes(:company).references(:companies) }.to raise_error(NoMethodError, /references/)
    end
  end

  it "rejects access to unloaded associations" do
    user = User.find(42)
    without_sql do
      expect { user.association(:company) }.to raise_error(ValueRecord::Associations::AssociationNotLoadedError)
    end
  end

  it "rejects partial selects with includes before reading rows" do
    scope = User.select(:id, :email).includes(:company)
    cold = @adapter.capture_queries(include_schema: true) do
      expect { scope.to_a }.to raise_error(ArgumentError, /partial select/)
    end
    expect(cold.schema_events.size).to eq(1)
    expect(cold.application_events).to be_empty
    without_sql do
      expect { scope.to_a }.to raise_error(ArgumentError, /partial select/)
    end
  end

  it "rejects an existing order or offset on either batch finder" do
    without_sql do
      %i[find_each find_in_batches].each do |method|
        expect { User.order(:email).public_send(method).to_a }.to raise_error(ArgumentError, /existing order/)
        expect { User.offset(1).public_send(method).to_a }.to raise_error(ArgumentError, /offset/)
      end
    end
  end

  it "requires explicit permission to update or delete every row" do
    without_sql do
      expect { User.update_all(active: false) }.to raise_error(ArgumentError, /allow_unfiltered: true/)
      expect { User.delete_all }.to raise_error(ArgumentError, /allow_unfiltered: true/)
    end
  end

  it "rejects unsupported bulk write clauses even with permission" do
    without_sql do
      scopes = {
        joins: User.joins(:company), limit: User.limit(1), offset: User.offset(1),
        order: User.order(:id), distinct: User.distinct, select: User.select(:email),
        group: User.group(:company_id), having: User.having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1))
      }
      scopes.each do |clause, scope|
        expect { scope.update_all(active: false, allow_unfiltered: true) }.to raise_error(ArgumentError, /#{clause}/)
        expect { scope.delete_all(allow_unfiltered: true) }.to raise_error(ArgumentError, /#{clause}/)
      end
    end
  end
end
