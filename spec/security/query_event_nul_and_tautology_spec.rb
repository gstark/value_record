# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "QueryEvent literal redaction, NUL-byte identifier rejection, and bulk-write tautology guards (P1 #17-#19)" do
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

  it "never leaks inline user literals from Arel eq, matches, or in predicates in QueryEvent#sql" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = build_user_class(adapter: adapter)
      table = user_class.arel_table

      canaries = ["canary-eq-token", "canary-match-token", "canary-in-token"]
      capture = adapter.capture_queries do
        user_class.where(table[:email].eq(canaries[0])).to_a
        user_class.where(table[:email].matches("%#{canaries[1]}%")).to_a
        user_class.where(table[:email].in([canaries[2], "other"])).to_a
        user_class.where(table[:email].eq(canaries[0])).exists?
      end

      expect(capture.application_events.size).to eq(4)
      capture.application_events.each do |event|
        canaries.each do |canary|
          expect(event.sql).not_to include(canary)
        end
      end
    end
  end

  it "rejects NUL bytes in Arel::Quoter and Adapter#quote_ident" do
    quoter = ValueRecord::Arel::Quoter.new
    expect { quoter.quote_table_name("items\0evil") }.to raise_error(ArgumentError, /null bytes/i)
    expect { quoter.quote_table_name("public.items\0evil") }.to raise_error(ArgumentError, /null bytes/i)
    expect { quoter.quote_column_name("col\0evil") }.to raise_error(ArgumentError, /null bytes/i)

    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      expect { adapter.quote_ident("items\0evil") }.to raise_error(ArgumentError, /null bytes/i)
    end
  end

  it "rejects tautology predicates in update_all and delete_all unless allow_unfiltered: true" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = build_user_class(adapter: adapter)
      user_class.table_metadata

      tautologies = [
        user_class.where.not(id: []),
        user_class.where(id: nil..nil),
        user_class.where(ValueRecord::Arel::Nodes::True.new),
        user_class.where(ValueRecord::Arel::Nodes::Not.new(ValueRecord::Arel::Nodes::False.new)),
        user_class.where(id: 42).or(user_class.where.not(id: []))
      ]

      queries = adapter.count_queries do
        tautologies.each do |rel|
          expect { rel.delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
          expect { rel.update_all(active: false) }.to raise_error(ArgumentError, /allow_unfiltered/)
        end
      end
      expect(queries).to eq(0)
      expect(user_class.where.not(id: []).update_all({active: false}, allow_unfiltered: true)).to be >= 1
    end
  end
end
