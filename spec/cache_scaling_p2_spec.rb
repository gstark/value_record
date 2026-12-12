# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "RowMapper plan cache, Schema::Cache O(1) insert, and Quoter LRU eviction (P2 #58-#60)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "caches multiple PG read plans without thrashing on alternating projections (P2 #58)" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      mapper = ValueRecord::RowMapper.new(mode: :projection)

      build_calls = 0
      original_build = mapper.method(:build_pg_plan)
      mapper.define_singleton_method(:build_pg_plan) do |*args|
        build_calls += 1
        original_build.call(*args)
      end

      10.times do
        adapter.execute_raw("SELECT id, email FROM users LIMIT 1") { |pg| mapper.map_pg_result(pg) }
        adapter.execute_raw("SELECT id, first_name FROM users LIMIT 1") { |pg| mapper.map_pg_result(pg) }
        adapter.execute_raw("SELECT id, active, lock_version FROM users LIMIT 1") { |pg| mapper.map_pg_result(pg) }
      end

      expect(build_calls).to eq(3)
    end
  end

  it "scales Schema::Cache linearly without O(N^2) hash copies across 2,000 tables (P2 #59)" do
    introspector = Object.new
    introspector.define_singleton_method(:connection_held?) { false }
    introspector.define_singleton_method(:inspect_table) do |name, schema: nil, primary_key: nil|
      ValueRecord::Schema::TableMetadata.new(
        schema: schema || "public",
        name: name,
        relation_kind: :table,
        columns: [],
        primary_key: primary_key
      )
    end

    cache = ValueRecord::Schema::Cache.new(introspector)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    2_000.times { |i| cache.fetch("table_#{i}") }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(cache.size).to eq(2_000)
    expect(elapsed).to be < 0.25
    expect(cache.fetch("table_0").name).to eq("table_0")
    expect(cache.fetch("table_1999").name).to eq("table_1999")
  end

  it "evicts only the oldest entries in Arel::Quoter without a full-cache wipe cliff (P2 #60)" do
    quoter = ValueRecord::Arel::Quoter.new

    hot = quoter.quote_column_name("hot_column")
    1_200.times do |i|
      quoter.quote_column_name("hot_column") if (i % 200).zero?
      quoter.quote_column_name("col_#{i}")
    end

    # Hot column stays cached (same frozen object identity) rather than getting wiped at 512/1024
    expect(quoter.quote_column_name("hot_column")).to equal(hot)
    expect(quoter.instance_variable_get(:@column_cache).size).to eq(1024)
  end
end
