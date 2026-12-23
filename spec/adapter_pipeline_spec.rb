# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Adapter#execute_raw_pipeline" do
  before(:context) { TestSupport::TestDatabase.setup! }
  it "executes sibling queries in pipeline mode, preserves order, and records instrumentation events" do
    TestSupport::TestDatabase.with_connection do |conn|
      TestSupport::TestDatabase.reset!(conn)
      adapter = ValueRecord::Adapter.from_connection(conn)

      conn.exec("INSERT INTO companies (id, name, slug, industry, active, created_at, updated_at) VALUES (1, 'Acme', 'acme', 'tech', true, NOW(), NOW())")
      conn.exec("INSERT INTO users (id, company_id, first_name, last_name, email, active, lock_version, bio, created_at, updated_at) VALUES (1, 1, 'Ada', 'Lovelace', 'ada@example.test', true, 0, NULL, NOW(), NOW())")

      queries = [
        ['SELECT "companies"."name" FROM "companies" WHERE "companies"."id" = $1', ["1"], true, :select],
        ['SELECT "users"."email" FROM "users" WHERE "users"."id" = $1', ["1"], true, :select]
      ]

      captured = adapter.capture_queries do
        adapter.execute_raw_pipeline(queries) do |pg_result, idx|
          [idx, pg_result.getvalue(0, 0)]
        end
      end

      expect(captured.result).to eq([[0, "Acme"], [1, "ada@example.test"]])
      expect(captured.application_events.size).to eq(2)
      expect(captured.application_events.map(&:sql)).to eq(queries.map(&:first))
      expect(conn.pipeline_status).to eq(PG::PQ_PIPELINE_OFF)
    end
  end

  it "exits pipeline mode cleanly on query error and keeps the connection usable" do
    TestSupport::TestDatabase.with_connection do |conn|
      TestSupport::TestDatabase.reset!(conn)
      adapter = ValueRecord::Adapter.from_connection(conn)

      queries = [
        ["SELECT 1::int", [], false, :select],
        ["SELECT * FROM nonexistent_pipeline_table_xyz", [], false, :select]
      ]

      expect do
        adapter.execute_raw_pipeline(queries) { |pg_result, _| pg_result.getvalue(0, 0) }
      end.to raise_error(ValueRecord::StatementError)

      expect(conn.pipeline_status).to eq(PG::PQ_PIPELINE_OFF)
      expect(adapter.execute("SELECT 42").rows).to eq([[42]])
    end
  end

  it "recovers from cached plan invalidation (0A000) inside a pipeline outside transactions" do
    TestSupport::TestDatabase.with_connection do |conn|
      adapter = ValueRecord::Adapter.from_connection(conn)
      conn.exec("DROP TABLE IF EXISTS pipeline_ddl_a, pipeline_ddl_b")
      conn.exec("CREATE TABLE pipeline_ddl_a (id INT PRIMARY KEY, name TEXT)")
      conn.exec("CREATE TABLE pipeline_ddl_b (id INT PRIMARY KEY, title TEXT)")
      conn.exec("INSERT INTO pipeline_ddl_a VALUES (1, 'a1')")
      conn.exec("INSERT INTO pipeline_ddl_b VALUES (1, 'b1')")

      queries = [
        ['SELECT * FROM "pipeline_ddl_a" WHERE id = $1', ["1"], true, :select],
        ['SELECT * FROM "pipeline_ddl_b" WHERE id = $1', ["1"], true, :select]
      ]

      # Warm prepared statements.
      first = adapter.execute_raw_pipeline(queries) { |r, _| r.nfields }
      expect(first).to eq([2, 2])

      # Alter one table so its prepared plan invalidates with 0A000.
      conn.exec("ALTER TABLE pipeline_ddl_a ADD COLUMN extra TEXT DEFAULT 'ok'")

      second = adapter.execute_raw_pipeline(queries) { |r, _| r.nfields }
      expect(second).to eq([3, 2])
      expect(conn.pipeline_status).to eq(PG::PQ_PIPELINE_OFF)
    ensure
      conn.exec("DROP TABLE IF EXISTS pipeline_ddl_a, pipeline_ddl_b")
    end
  end
end
