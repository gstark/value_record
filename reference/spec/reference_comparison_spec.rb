# frozen_string_literal: true

require "bigdecimal"
require "bundler"
require "json"
require "rubygems/package"
require "securerandom"
require "spec_helper"
require "tempfile"
require File.expand_path("../comparator", __dir__)

RSpec.describe ReferenceComparison::Comparator do
  def run_pair(name, schema: 1, queries: 1, reference_queries: queries, **options)
    database = "value_record_test_ref_#{SecureRandom.hex(6)}"
    result = described_class.run_pair(name, database_name: database, **options)
    expect(result.candidate.fetch("rails_loaded")).to be(false)
    expect(result.reference.fetch("schema_query_count")).to be_positive unless schema.zero?
    expect(result.candidate.fetch("schema_query_count")).to eq(schema)
    expect(result.reference.fetch("application_query_count")).to eq(reference_queries)
    expect(result.candidate.fetch("application_query_count")).to eq(queries)
    [result.reference, result.candidate].each do |cold|
      read = cold.except("warm", "rails_loaded", "fallback_methods", "forbidden_gems")
      expect(cold.fetch("warm")).to eq(read.merge("schema_query_count" => 0))
    end
    result
  ensure
    TestSupport::TestDatabase.drop!(database)
  end

  it "runs Active Record 8.1.4.1 separately from a Rails-free ValueRecord" do
    result = run_pair(:find_user_42)
    expect(result.reference).to include("engine" => "active_record", "version" => "8.1.4.1")
    expect(result.candidate).to include("engine" => "value_record", "rails_loaded" => false)
    expect(result.candidate.fetch("fallback_methods")).to be_empty
    expect(result.candidate.fetch("forbidden_gems")).to be_empty
    expect(result.reference.fetch("schema_query_count")).to be > result.candidate.fetch("schema_query_count")
    changed = result.candidate.merge("schema_query_count" => 2)
    expect(described_class.compare(result.reference, changed).differences)
      .to eq([{field: :schema_query_count, expected: 1, candidate: 2}])
  end

  it "pages the documented active users with email in id order" do
    result = run_pair(:active_contacts_page)
    expect(result.differences).to be_empty
    expect(result.candidate.fetch("rows")).to eq([
      {"id" => {"type" => "Integer", "value" => 43}, "email" => {"type" => "String", "value" => "alex@example.com"}},
      {"id" => {"type" => "Integer", "value" => 46}, "email" => {"type" => "String", "value" => "jo@example.com"}}
    ])
    expect(result.reference.dig("queries", 0, "sql")).to end_with("LIMIT $2 OFFSET $3")
    expect(result.candidate.dig("queries", 0, "executed_sql")).to end_with("LIMIT 2 OFFSET 1")
    expect(result.candidate.dig("queries", 0, "serialized_binds")).to eq(["t"])
  end

  {
    scopes_first: [43],
    scopes_last: [45],
    not_null: [42, 43, 44, 46],
    excluded_ids: [44, 45, 46],
    exclude_nothing: [42, 43, 44, 45, 46],
    excluded_companies: [],
    inclusive_range: [43, 44, 45],
    exclusive_range: [43, 44],
    endless_range: [44, 45, 46],
    beginless_range: [42, 43],
    nullable_emails: [42, 45],
    either_condition: [42, 43, 45],
    both_conditions: [45],
    merged_clauses: [46, 45],
    replaced_condition: [44],
    without_filters: [42, 43, 44, 45, 46],
    without_active: [44, 45],
    without_order_limit: [42, 43, 45, 46],
    ordered: [44, 46, 45, 43, 42],
    reordered: [46, 45, 44, 43, 42],
    reversed: [42, 43, 45, 46, 44],
    reversed_default: [46, 45, 44, 43, 42]
  }.each do |name, ids|
    it "matches composed queries for #{name}" do
      result = run_pair(name)
      expect(result.differences).to be_empty
      expect(result.candidate.fetch("error")).to be_nil
      expect(result.candidate.fetch("rows").map { |row| row.dig("id", "value") }).to eq(ids)
    end
  end

  it "returns no rows or application queries for none" do
    result = run_pair(:no_users, schema: 0, queries: 0)
    expect(result.differences).to be_empty
    expect(result.candidate).to include("rows" => [], "error" => nil, "queries" => [])
  end

  def expect_differences(result, *fields)
    expect(result.differences.map { |diff| [diff[:field], diff[:warm]] }.uniq)
      .to eq([nil, true].flat_map { |warm| fields.map { |field| [field, warm] } })
  end

  def typed(value)
    JSON.parse(JSON.generate(ReferenceComparison::Normalizer.typed(value)))
  end

  describe "ordered finders" do
    {
      find_two: [42, 43], first_two: [42, 43], last_user: [46],
      last_two: [45, 46], bounded_last: [43]
    }.each do |name, ids|
      it "matches #{name} in result order" do
        result = run_pair(name)
        expect(result.differences).to be_empty
        expect(result.candidate.fetch("rows").map { |row| row.fetch("id") }).to eq(ids.map { |id| typed(id) })
      end
    end

    {take_user: 1, take_two: 2}.each do |name, count|
      it "matches #{name} without adding an implicit order" do
        result = run_pair(name)
        expect(result.differences).to be_empty
        expect(result.candidate.fetch("rows").size).to eq(count)
        expect(result.candidate.dig("queries", 0, "executed_sql")).to eq(%(SELECT "users".* FROM "users" LIMIT #{count}))
      end
    end

    it "deduplicates keys with IN while Rails uses a single-key lookup" do
      result = run_pair(:find_duplicate)
      expect_differences(result, :sql, :binds)
      expect(result.candidate.fetch("rows")).to match([a_hash_including("id" => typed(42))])
      expect(result.candidate.dig("queries", 0, "sql")).to end_with('WHERE "users"."id" IN ($1)')
      expect(result.candidate.dig("queries", 0, "binds")).to eq([typed(42)])
      expect(result.reference.dig("queries", 0, "sql")).to end_with('WHERE "users"."id" = $1 LIMIT $2')
      expect(result.reference.dig("queries", 0, "binds")).to eq([typed(42), typed(1)])
    end

    it "raises RecordNotFound for a partially missing list" do
      result = run_pair(:find_partly_missing)
      expect(result.differences).to be_empty
      expect(result.reference.dig("error", "class")).to eq("ActiveRecord::RecordNotFound")
      expect(result.candidate.dig("error", "class")).to eq("ValueRecord::RecordNotFound")
      expect(result.candidate.fetch("rows")).to be_empty
      expect(result.candidate.dig("queries", 0, "binds")).to eq([typed(42), typed(999)])
    end
  end

  describe "existence checks and scalar readers" do
    emails = ["sam@example.com", "alex@example.com", "lee@example.com", nil, "jo@example.com"]
    ids = [42, 43, 44, 45, 46]
    {
      exists: [true, 0], exists_id: [true, 1], exists_missing: [false, 1], exists_email: [true, 1],
      any_users: [true, 0], none_users: [false, 0], empty_users: [false, 0],
      pluck_email: [emails, 0], pluck_contacts: [ids.zip(emails), 0], pluck_replaces_select: [ids, 0],
      pluck_distinct: [[1, 2, nil], 0], pick_email: [emails.first, 0], pick_contact: [[42, emails.first], 0],
      pick_missing: [nil, 1], ordered_ids: [ids, 1]
    }.each do |name, (expected, schema)|
      it "matches the typed value of #{name}" do
        result = run_pair(name, schema: schema)
        expect(result.differences).to be_empty
        expect(result.candidate.fetch("calculation")).to eql(typed(expected))
      end
    end
  end

  describe "keyset batches" do
    {
      user_batches: [[[42, 43], [44, 45], [46]], 3],
      descending_each: [[46, 45, 44, 43, 42], 3]
    }.each do |name, (expected, count)|
      it "matches the keys and queries for #{name}" do
        result = run_pair(name, queries: count)
        expect(result.differences).to be_empty
        expect(result.candidate.fetch("calculation")).to eql(typed(expected))
      end
    end

    def batch_query(predicate, *bounds)
      sql = %(SELECT "users".* FROM "users" WHERE #{predicate} ORDER BY "users"."id" ASC LIMIT $#{bounds.size + 1})
      a_hash_including("sql" => sql, "binds" => [*bounds, 2].map { |value| typed(value) })
    end

    it "replaces the start bound with the cursor while Rails keeps both" do
      result = run_pair(:bounded_each, queries: 2)
      expect_differences(result, :sql, :binds)
      expect(result.candidate.fetch("calculation")).to eql(typed([43, 44, 45]))
      expect(result.reference.fetch("queries")).to match([
        batch_query('"users"."id" >= $1 AND "users"."id" <= $2', 43, 45),
        batch_query('"users"."id" >= $1 AND "users"."id" <= $2 AND "users"."id" > $3', 43, 45, 44)
      ])
      expect(result.candidate.fetch("queries")).to match([
        batch_query('"users"."id" <= $1 AND "users"."id" >= $2', 45, 43),
        batch_query('"users"."id" <= $1 AND "users"."id" > $2', 45, 44)
      ])
    end

    it "rejects the existing order that Rails replaces with primary key order" do
      result = run_pair(:ordered_each, schema: 0, queries: 0, reference_queries: 1)
      expect_differences(result, :error, :query_count, :application_query_count, :calculation, :sql, :binds)
      expect(result.candidate.fetch("error")).to include("class" => "ArgumentError", "message" => /existing order/)
      expect(result.reference.fetch("calculation")).to eq(typed([42, 43, 44, 45, 46]))
      expect(result.reference.dig("queries", 0, "binds")).to eq([typed(1000)])
      expect(result.reference.dig("queries", 0, "sql")).to end_with('ORDER BY "users"."id" ASC LIMIT $1')
    end
  end

  describe "explicit eager loading" do
    it "loads companies and posts for five users in three queries" do
      result = run_pair(:included_users, schema: 3, queries: 3)
      expect_differences(result, :sql, :binds)
      reference, candidate = [result.reference, result.candidate].map { |output| output.fetch("queries") }
      expect(candidate.map { |query| query.fetch("sql") }).to eq([
        reference.dig(0, "sql"),
        'SELECT "companies".* FROM "companies" WHERE "companies"."id" = ANY($1::int8[])',
        'SELECT "posts".* FROM "posts" WHERE "posts"."user_id" = ANY($1::int8[]) ORDER BY "posts"."id" ASC'
      ])
      # Rails binds each key. ValueRecord binds the same keys as one array.
      expect(candidate.drop(1).map { |query| query.fetch("binds") })
        .to eq(reference.drop(1).map { |query| [{"type" => "Array", "value" => query.fetch("binds")}] })
      expected = [
        [42, 1, "North Press", [1, 2]], [43, 1, "North Press", [3]],
        [44, 2, "Oak Studio", [4]], [45, 2, "Oak Studio", []], [46, nil, nil, []]
      ]
      expect(result.candidate.fetch("calculation")).to eql(typed(expected))
    end

    it "filters parents by published posts and preloads their drafts too" do
      result = run_pair(:included_authors, schema: 2, queries: 2, reference_queries: 1)
      expect_differences(result, :query_count, :application_query_count, :calculation, :sql, :binds)
      join = 'INNER JOIN "posts" ON "posts"."user_id" = "users"."id" WHERE "posts"."published" = $1 ORDER BY "users"."id" ASC'
      [result.reference, result.candidate].each do |output|
        expect(output.dig("queries", 0, "sql")).to start_with("SELECT DISTINCT ").and end_with(join)
        expect(output.dig("queries", 0, "binds")).to eq([typed(true)])
      end
      expect(result.candidate.dig("queries", 1, "sql")).to end_with('WHERE "posts"."user_id" = ANY($1::int8[]) ORDER BY "posts"."id" ASC')
      expect(result.candidate.dig("queries", 1, "binds")).to eq([typed([42, 43])])
      expect(result.candidate.fetch("calculation")).to eql(typed([[42, [1, 2]], [43, [3]]]))
      expect(result.reference.fetch("calculation")).to eql(typed([[42, [1]], [43, [3]]]))
    end

    it "rejects an included table filter that Rails turns into an implicit join" do
      result = run_pair(:implicit_company_join, schema: 0, queries: 0, reference_queries: 1)
      expect_differences(result, :error, :query_count, :application_query_count, :sql, :binds, :rows)
      expect(result.candidate.fetch("error")).to include("class" => "ArgumentError", "message" => /explicit join/)
      expect(result.reference.dig("queries", 0, "sql")).to include('LEFT OUTER JOIN "companies"')
      expect(result.reference.dig("queries", 0, "binds")).to eq([typed("North Press")])
      expect(result.reference.fetch("rows").map { |row| row.fetch("id") }).to eq([typed(42), typed(43)])
    end
  end

  describe "joined queries" do
    {
      north_press_users: [[42, 43], 2],
      active_north_press_users: [[42, 43], 2],
      users_joining_posts: [[42, 42, 43, 44], 1],
      users_joining_posts_and_author: [[42, 42, 43, 44], 1],
      distinct_post_authors: [[42, 43, 44], 1],
      users_left_joining_posts: [[42, 42, 43, 44, 45, 46], 1],
      users_with_null_post_id: [[45, 46], 2],
      north_press_posts: [[1, 2, 3], 3],
      companies_with_published_posts: [[1], 3],
      users_missing_posts: [[45, 46], 1],
      users_missing_company: [[46], 2],
      users_associated_with_posts: [[42, 43, 44], 1],
      published_post_authors: [[42, 43], 2]
    }.each do |name, (ids, schema)|
      it "matches ordered rows and duplicates for #{name}" do
        result = run_pair(name, schema: schema)
        expect(result.differences).to be_empty
        expect(result.candidate.fetch("rows").map { |row| row.dig("id", "value") }).to eq(ids)
      end
    end

    it "limits the ordered contacts selected through a company join" do
      result = run_pair(:joined_contacts, schema: 2)
      expect(result.differences).to be_empty
      expect(result.candidate.fetch("rows")).to eq([
        {"id" => {"type" => "Integer", "value" => 42}, "contact" => {"type" => "String", "value" => "sam@example.com"}},
        {"id" => {"type" => "Integer", "value" => 43}, "contact" => {"type" => "String", "value" => "alex@example.com"}}
      ])
    end

    it "returns frozen user snapshots without loading either joined association" do
      result = run_pair(:users_joining_company_and_posts, schema: 2)
      expect(result.differences).to be_empty
      rows = result.candidate.fetch("rows")
      expect(rows.map { |row| row.dig("id", "value") }).to eq([42, 42, 43, 44])
      expect(rows.map(&:keys)).to all(match_array(TestSupport::Fixtures.data.fetch(:users).first.keys.map(&:to_s)))
      expect(result.candidate.fetch("shape")).to eq(
        "class" => "User", "deeply_frozen" => true, "company_loaded" => false, "posts_loaded" => false
      )
    end
  end

  describe "calculations" do
    it "preserves typed group keys and exact decimals regardless of group order" do
      groups = {[nil, false] => BigDecimal("42.5000000000000001"), [1, true] => 44.0}
      normalized = ReferenceComparison::Normalizer.typed(groups)
      expect(normalized).to eql(ReferenceComparison::Normalizer.typed(groups.to_a.reverse.to_h))
      expect(normalized.fetch(:type)).to eq("Hash")
      expect(normalized.fetch(:value)).to contain_exactly(
        {
          key: {type: "Array", value: [{type: "NilClass", value: nil}, {type: "FalseClass", value: false}]},
          value: {type: "BigDecimal", value: "42.5000000000000001"}
        },
        {
          key: {type: "Array", value: [{type: "Integer", value: 1}, {type: "TrueClass", value: true}]},
          value: {type: "Float", value: 44.0}
        }
      )
    end

    it "reports a change in calculation type on the warm read" do
      result = run_pair(:average_user_id, schema: 0)
      decimal = {"type" => "BigDecimal", "value" => "44.0"}
      float = {"type" => "Float", "value" => 44.0}
      expect(result.candidate.fetch("calculation")).to eql(decimal)
      warm = result.candidate.fetch("warm").merge("calculation" => float)
      comparison = described_class.compare(result.candidate, result.candidate.merge("warm" => warm))
      expect(comparison.differences).to eq([{field: :calculation, reference: decimal, candidate: float, warm: true}])
    end

    {
      user_count: [5, 0],
      email_count: [4, 0],
      active_user_count: [4, 1],
      distinct_company_count: [2, 0],
      user_id_sum: [220, 1],
      empty_user_id_sum: [0, 1],
      minimum_user_id: [42, 0],
      maximum_user_id: [46, 0],
      average_user_id: [BigDecimal(44), 0],
      average_float_id: [44.0, 0],
      empty_minimum_user_id: [nil, 1],
      empty_average_user_id: [nil, 1],
      minimum_first_name: ["Alex", 0],
      latest_user_creation: [Time.utc(2025, 1, 5), 0],
      users_per_company: [{1 => 2, 2 => 2, nil => 1}, 0],
      users_per_company_and_status: [{[1, true] => 2, [2, false] => 1, [2, true] => 1, [nil, true] => 1}, 0],
      companies_with_multiple_users: [{1 => 2, 2 => 2}, 0],
      posts_per_author: [{42 => 2, 43 => 1, 44 => 1}, 1],
      users_per_existing_company: [{1 => 2, 2 => 2, 3 => 0}, 1],
      post_id_sum_per_company: [{1 => 6, 2 => 4}, 2],
      minimum_user_id_per_company: [{1 => 42, 2 => 44, nil => 46}, 0],
      average_user_id_per_company: [{1 => BigDecimal("42.5"), 2 => BigDecimal("44.5"), nil => BigDecimal(46)}, 0]
    }.each do |name, (expected, schema)|
      it "matches the typed result of #{name}" do
        result = run_pair(name, schema: schema)
        expect_differences(result, :sql)
        expect(result.candidate.fetch("calculation")).to eql(typed(expected))

        # Rails selects the aggregate first. ValueRecord selects group keys first.
        projections, clauses = [result.reference, result.candidate].map do |output|
          select, from = output.dig("queries", 0, "sql").delete_prefix("SELECT ").split(" FROM ", 2)
          [select.gsub(/ AS "\w+"/, "").split(", "), from]
        end.transpose
        expect(projections.last).to eq(projections.first.rotate)
        expect(clauses.last).to eq(clauses.first.sub("HAVING (COUNT(*) >= $1)", "HAVING COUNT(*) >= $1"))
      end
    end

    it "counts two rows with a bound limit in Rails and an ordered literal limit in ValueRecord" do
      result = run_pair(:limited_user_count, schema: 0)
      expect_differences(result, :sql, :binds)
      expect(result.candidate.fetch("calculation")).to eq("type" => "Integer", "value" => 2)
      expect(result.reference.dig("queries", 0, "sql")).to eq('SELECT COUNT(*) FROM (SELECT 1 AS one FROM "users" LIMIT $1) subquery_for_count')
      expect(result.candidate.dig("queries", 0, "sql")).to eq(
        'SELECT COUNT(*) AS "__vr_calc" FROM (SELECT 1 AS one FROM "users" ORDER BY "users"."id" ASC LIMIT 2) subquery_for_count'
      )
      expect(result.reference.dig("queries", 0, "binds")).to eq([{"type" => "Integer", "value" => 2}])
      expect(result.candidate.dig("queries", 0, "binds")).to be_empty
    end

    {
      sum: ["SUM", "ASC", 220, 85, 1],
      minimum: ["MIN", "DESC", 42, 45, 0],
      maximum: ["MAX", "ASC", 46, 43, 0],
      average: ["AVG", "ASC", BigDecimal(44), BigDecimal("42.5"), 0]
    }.each do |method, (function, direction, all, bounded, schema)|
      it "limits rows before #{method} while Rails limits the aggregate result" do
        result = run_pair(:"limited_user_id_#{method}", schema: schema)
        expect_differences(result, :calculation, :sql, :binds)
        expect(result.reference.fetch("calculation")).to eql(typed(all))
        expect(result.candidate.fetch("calculation")).to eql(typed(bounded))
        expect(result.reference.dig("queries", 0, "sql")).to eq(%(SELECT #{function}("users"."id") FROM "users" LIMIT $1))
        expect(result.candidate.dig("queries", 0, "sql")).to eq(
          %(SELECT #{function}(subquery_for_#{method}."__vr_calc_col") AS "__vr_calc" FROM ) +
          %((SELECT "users"."id" AS "__vr_calc_col" FROM "users" ORDER BY "users"."id" #{direction} LIMIT 2) subquery_for_#{method})
        )
        expect(result.reference.dig("queries", 0, "binds")).to eq([typed(2)])
        expect(result.candidate.dig("queries", 0, "binds")).to be_empty
      end
    end
  end

  it "executes a false predicate for an empty array while Rails skips the query" do
    result = run_pair(:empty_ids, reference_queries: 0)
    expect_differences(result, :query_count, :application_query_count, :sql, :binds)
    expect(result.candidate).to include("rows" => [], "error" => nil)
    expect(result.candidate.fetch("queries")).to match([a_hash_including("sql" => /WHERE 1=0 ORDER BY/, "binds" => [])])
  end

  {active_posts: [1, 2, 3], inactive_posts: [4], no_author_posts: []}.each do |name, ids|
    it "runs #{name} as a single subquery" do
      result = run_pair(name, schema: 2)
      if name == :no_author_posts
        expect_differences(result, :sql)
        sql = result.reference.dig("queries", 0, "sql")
        expect(result.candidate.dig("queries", 0, "sql")).to eq(sql.sub("WHERE (1=0)", "WHERE 1=0"))
      else
        expect(result.differences).to be_empty
      end
      expect(result.candidate.fetch("rows").map { |row| row.dig("id", "value") }).to eq(ids)
      expect(result.candidate.dig("queries", 0, "sql")).to include('IN (SELECT "users"."id"')
    end
  end

  it "returns immutable projections while Rails returns partial models" do
    result = run_pair(:partial_users)
    expect(result.differences).to be_empty
    expect(result.reference.fetch("shape")).to eq(
      "class" => "User", "active_record" => true, "reader_error" => "ActiveModel::MissingAttributeError"
    )
    expect(result.candidate.fetch("shape")).to eq(
      "class" => "ValueRecord::Projection", "deeply_frozen" => true,
      "reader_error" => "NoMethodError", "fetch_error" => "KeyError", "update_error" => "TypeError"
    )
    rows = result.candidate.fetch("rows")
    expect(rows.map(&:keys)).to all(eq(%w[id email]))
    expect(rows.fetch(3).fetch("email")).to eq("type" => "NilClass", "value" => nil)
  end

  it "restores complete models after reselect" do
    result = run_pair(:restored_users)
    expect(result.differences).to be_empty
    [result.reference, result.candidate].each do |output|
      expect(output.dig("shape", "class")).to eq("User")
      expect(output.fetch("rows").first.keys).to match_array(TestSupport::Fixtures.data.fetch(:users).first.keys.map(&:to_s))
    end
  end

  it "binds the SQL expression before the scope predicate" do
    result = run_pair(:user_summaries)
    expect(result.differences).to be_empty
    query = result.candidate.fetch("queries").first
    expect(query.fetch("sql")).to include("COALESCE(bio, $1) AS summary", '"active" = $2')
    expect(query.fetch("serialized_binds")).to eq(["none", "t"])
    expect(result.candidate.fetch("rows").map { |row| row.dig("summary", "value") })
      .to eq(%w[Editor none Illustrator none])
  end

  {
    aliased_users: ["user_id", [42, 43, 44, 45, 46]],
    reselected_users: ["first_name", %w[Sam Alex Alex Ari Jo]],
    distinct_companies: ["company_id", [1, 2, nil]],
    repeated_companies: ["company_id", [1, 1, 2, 2, nil]]
  }.each do |name, (column, values)|
    it "matches #{name} except for the nil id Rails adds to partial models" do
      result = run_pair(name)
      expect_differences(result, :rows)
      expect(result.candidate.dig("shape", "class")).to eq("ValueRecord::Projection")
      rows = result.candidate.fetch("rows")
      expect(rows.map { |row| row.fetch(column).fetch("value") }).to eq(values)
      expect(rows.map(&:keys)).to all(eq((name == :aliased_users) ? %w[user_id contact] : [column]))
      expect(result.reference.fetch("rows")).to eq(rows.map { |row| row.merge("id" => {"type" => "NilClass", "value" => nil}) })
    end
  end

  %i[incompatible_or incompatible_and].each do |name|
    it "rejects #{name} before execution in both engines" do
      result = run_pair(name, schema: 0, queries: 0)
      expect(result.differences).to be_empty
      [result.reference, result.candidate].each do |output|
        expect(output.fetch("error")).to include("kind" => "argument_error", "class" => "ArgumentError",
          "message" => /structurally compatible.*limit/)
        expect(output.fetch("queries")).to be_empty
      end
    end
  end

  {raw_where: "active = TRUE", raw_select: "UPPER(email) AS contact", raw_order: "id DESC"}.each do |name, fragment|
    it "rejects #{name} without SQL while Rails executes the fragment" do
      result = run_pair(name, schema: 0, queries: 0, reference_queries: 1)
      expect_differences(result, :error, :query_count, :application_query_count, :sql, :binds, :rows)
      expect(result.reference.fetch("error")).to be_nil
      expect(result.reference.fetch("rows").size).to eq(1)
      expect(result.reference.dig("queries", 0, "sql")).to include(fragment)
      expect(result.candidate.dig("error", "class")).to eq("ArgumentError")
      expect(result.candidate).to include("queries" => [], "rows" => [])
    end
  end

  it "matches Sam Rivera's typed row and the id and limit binds in a single query" do
    result = run_pair(:find_user_42)
    expect(result).to be_frozen
    expect(result).to be_match
    expect(result.differences).to eq([])
    [result.reference, result.candidate].each do |output|
      expect(output).to include("query_name" => "find_user_42", "query_count" => 1, "error" => nil)
      expect(output.fetch("queries")).to match([a_hash_including(
        "sql" => /WHERE .*id.* = \$1 LIMIT \$2/,
        "binds" => [{"type" => "Integer", "value" => 42}, {"type" => "Integer", "value" => 1}]
      )])
      expect(output.fetch("rows")).to match([a_hash_including(
        "id" => {"type" => "Integer", "value" => 42},
        "first_name" => {"type" => "String", "value" => "Sam"},
        "last_name" => {"type" => "String", "value" => "Rivera"},
        "active" => {"type" => "TrueClass", "value" => true},
        "created_at" => {"type" => "Time", "value" => "2025-01-01T00:00:00Z"}
      )])
    end
  end

  it "matches active users with email in id order, including typed nulls" do
    result = run_pair(:active_users_with_email)
    expect(result).to be_match
    expect(result.differences).to be_empty
    [result.reference, result.candidate].each do |output|
      expect(output.fetch("query_count")).to eq(1)
      expect(output.dig("queries", 0, "binds")).to eq([{"type" => "TrueClass", "value" => true}])
      rows = output.fetch("rows")
      expect(rows.map { |row| row.dig("id", "value") }).to eq([42, 43, 46])
      expect(rows.last.fetch("company_id")).to eq("type" => "NilClass", "value" => nil)
    end
  end

  {
    find_user_42_string: [[42], [42, 1], ["42"], '"id" = $1 LIMIT $2'],
    active_company_1_users: [[42, 43], [true, 1], ["t", "1"], '"active" = $1 AND "users"."company_id" = $2 ORDER BY "users"."id" ASC'],
    users_without_email: [[45], [], [], '"email" IS NULL ORDER BY "users"."id" ASC'],
    not_active_alex: [[42, 44, 45, 46], ["Alex", true], ["Alex", "t"], 'NOT ("users"."first_name" = $1 AND "users"."active" = $2) ORDER BY "users"."id" ASC'],
    latest_two_active_users: [[46, 45], [true, 2], ["t"], '"active" = $1 ORDER BY "users"."id" DESC LIMIT $2'],
    latest_active_user: [[46], [true, 1], ["t"], '"active" = $1 ORDER BY "users"."id" DESC LIMIT $2'],
    first_active_user: [[42], [true, 1], ["t"], '"active" = $1 ORDER BY "users"."id" ASC LIMIT $2'],
    find_by_email_hit: [[42], ["sam@example.com", 1], ["sam@example.com"], '"email" = $1 LIMIT $2'],
    find_by_email_miss: [[], ["missing@example.com", 1], ["missing@example.com"], '"email" = $1 LIMIT $2'],
    find_company: [[2], [2, 1], ["2"], '"id" = $1 LIMIT $2'],
    published_posts: [[1, 3], [true], ["t"], '"published" = $1 ORDER BY "posts"."id" ASC']
  }.each do |name, (ids, values, serialized, sql)|
    it "matches cold and warm reads for #{name}" do
      result = run_pair(name)
      expect(result).to be_match
      expect(result.candidate.fetch("error")).to be_nil
      expect(result.candidate.fetch("rows").map { |row| row.dig("id", "value") }).to eq(ids)
      query = result.candidate.fetch("queries").first
      expect(query.fetch("sql")).to end_with(sql)
      expect(query.fetch("binds")).to eql(values.map { |value| {"type" => value.class.name, "value" => value} })
      # ValueRecord serializes predicates for PostgreSQL and emits LIMIT as
      # a literal. Active Record passes Ruby values and binds the limit too.
      expect(query.fetch("serialized_binds")).to eq(serialized)
      expect(query.fetch("executed_sql")).to end_with(" LIMIT #{values.last}") if sql.include?(" LIMIT ")
    end
  end

  %i[missing_first_bang missing_find_by_bang].each do |name|
    it "matches the exception and executed query for #{name}" do
      result = run_pair(name)
      expect(result).to be_match
      expect(result.reference.dig("error", "class")).to eq("ActiveRecord::RecordNotFound")
      expect(result.candidate.fetch("error")).to eq("kind" => "record_not_found", "class" => "ValueRecord::RecordNotFound")
      expect(result.candidate.fetch("rows")).to be_empty
      expect(result.candidate.dig("queries", 0, "serialized_binds")).to eq(["missing@example.com"])
    end
  end

  it "reports Ari Patel as the extra row when the email predicate is omitted" do
    result = run_pair(:mismatched_predicate_probe)
    expect(result).not_to be_match
    expect(result.differences.map { |diff| diff[:field] }).to eq(%i[sql rows sql rows])
    expect(result.differences.first.fetch(:reference)).to include('"email" IS NOT NULL')
    expect(result.differences.first.fetch(:candidate)).not_to include('"email" IS NOT NULL')
    expect(result.differences[1]).to match({
      field: :rows, index: 2, reference: nil,
      candidate: a_hash_including(
        "id" => {"type" => "Integer", "value" => 45},
        "first_name" => {"type" => "String", "value" => "Ari"},
        "last_name" => {"type" => "String", "value" => "Patel"},
        "email" => {"type" => "NilClass", "value" => nil}
      )
    })
  end

  it "matches missing records by error kind while retaining each exception class" do
    result = run_pair(:missing_user)
    expect(result).to be_match
    expect(result.reference.dig("error", "class")).to eq("ActiveRecord::RecordNotFound")
    expect(result.candidate.dig("error", "class")).to eq("ValueRecord::RecordNotFound")
    [result.reference, result.candidate].each do |output|
      expect(output.dig("error", "kind")).to eq("record_not_found")
      expect(output.fetch("rows")).to eq([])
      expect(output.fetch("query_count")).to eq(1)
      expect(output.dig("queries", 0, "binds")).to eq([
        {"type" => "Integer", "value" => 999_999}, {"type" => "Integer", "value" => 1}
      ])
    end
  end

  it "compares both literal pagination clauses as ordered integer binds" do
    sql = "SELECT * FROM users WHERE active = $1 LIMIT 2 OFFSET 1"
    query = ReferenceComparison::Normalizer.value_record_query(sql, [true])
    expect(query.fetch(:executed_sql)).to eq(sql)
    expect(query.fetch(:sql)).to end_with("LIMIT $2 OFFSET $3")
    expect(query.fetch(:binds)).to eq([
      {type: "TrueClass", value: true}, {type: "Integer", value: 2}, {type: "Integer", value: 1}
    ])
  end

  it "normalizes whitespace and generated aliases without changing query semantics" do
    normalize = ReferenceComparison::Normalizer.method(:normalize_sql)
    sql = <<~SQL
      SELECT "users_t0"."id" AS t0_r0, "users_t0"."email" AS t0_r1
      FROM "users" AS "users_t0" WHERE "users_t0"."active" = $1 ORDER BY "users_t0"."id" ASC
    SQL
    renumbered = sql.tr("\n", " ").gsub("t0", "t7").gsub("r0", "r8").gsub("r1", "r9")
    expect(normalize.call(sql)).to eq(normalize.call(renumbered))
    expect(normalize.call(sql)).not_to include("\n")
    ['"active"', '"email"', "ASC", "= $1"].zip(['"published"', '"bio"', "DESC", "<> $1"]).each do |from, to|
      expect(normalize.call(sql)).not_to eq(normalize.call(sql.sub(from, to)))
    end
    literal = %q(SELECT "id_t8", 'a  t7_r2' FROM "users")
    expect(normalize.call(literal)).to eq(literal)
  end

  it "reports differences in error kind, count, ordered typed binds and ordered typed rows" do
    integer = {"type" => "Integer", "value" => 1}
    float = {"type" => "Float", "value" => 1.0}
    reference = {
      "error" => nil, "query_count" => 1, "application_query_count" => 1, "schema_query_count" => 12,
      "queries" => [{"sql" => "SELECT $1, $2", "binds" => [integer, float]}],
      "rows" => [{"id" => integer}, {"id" => float}]
    }
    candidate = {
      "error" => {"kind" => "record_not_found"}, "query_count" => 2,
      "application_query_count" => 2, "schema_query_count" => 1,
      "queries" => [{"sql" => "SELECT $1, $2", "binds" => [float, integer]}, {"sql" => "SELECT 1", "binds" => []}],
      "rows" => reference.fetch("rows").reverse
    }
    result = described_class.compare(reference, candidate)
    expect(result.differences).to eq([
      {field: :error, reference: nil, candidate: "record_not_found"},
      {field: :query_count, reference: 1, candidate: 2},
      {field: :application_query_count, reference: 1, candidate: 2},
      {field: :sql, index: 1, reference: nil, candidate: "SELECT 1"},
      {field: :binds, index: 0, reference: [integer, float], candidate: [float, integer]},
      {field: :binds, index: 1, reference: nil, candidate: []},
      {field: :rows, index: 0, reference: {"id" => integer}, candidate: {"id" => float}},
      {field: :rows, index: 1, reference: {"id" => float}, candidate: {"id" => integer}}
    ])
  end

  it "rejects each SQL change even when the binds and rows match" do
    result = run_pair(:not_active_alex)
    query = result.candidate.fetch("queries").first
    sql = query.fetch("sql")
    [sql.sub("first_name", "last_name"), sql.sub(" = ", " <> "), sql.sub(" AND ", " OR "),
      sql.delete("()"), sql.sub("ASC", "DESC")].each do |changed|
      candidate = result.candidate.merge("queries" => [query.merge("sql" => changed)])
      comparison = described_class.compare(result.reference, candidate)
      expect(comparison.differences).to eq([{field: :sql, index: 0, reference: sql, candidate: changed}])
    end
  end

  it "rejects a wrong predicate value, bind type or literal limit with identical rows" do
    result = run_pair(:latest_two_active_users)
    query = result.candidate.fetch("queries").first
    sql = query.fetch("executed_sql")
    [[sql, false], [sql, "t"], [sql.sub("LIMIT 2", "LIMIT 1"), true]].each do |statement, value|
      changed = ReferenceComparison::Normalizer.value_record_query(statement, [value])
      candidate = result.candidate.merge("queries" => [JSON.parse(JSON.generate(changed))])
      comparison = described_class.compare(result.reference, candidate)
      expect(comparison.differences).to match([a_hash_including(field: :binds, index: 0)])
    end
  end

  it "rejects a change to any one result or count on the second read" do
    result = run_pair(:latest_two_active_users)
    warm = result.candidate.fetch("warm")
    rows = warm.fetch("rows")
    [
      ["rows", rows.drop(1)], ["rows", rows + [rows.last]], ["rows", rows.reverse],
      ["error", {"kind" => "record_not_found"}], ["application_query_count", 2], ["schema_query_count", 1]
    ].each do |field, value|
      candidate = result.candidate.merge("warm" => warm.merge(field => value))
      comparison = described_class.compare(result.reference, candidate)
      expect(comparison).not_to be_match
      expect(comparison.differences).to all(include(field: field.to_sym, warm: true))
    end
  end

  it "allows a named candidate override and reports missing rows with their indexes" do
    result = run_pair(:active_users_with_email, candidate_query: :find_user_42)
    expect(result.reference.fetch("query_name")).to eq("active_users_with_email")
    expect(result.candidate.fetch("query_name")).to eq("find_user_42")
    missing = result.differences.select { |diff| diff[:field] == :rows && !diff[:warm] }
    expect(missing.map { |diff| [diff[:index], diff.dig(:reference, "id", "value"), diff[:candidate]] })
      .to eq([[1, 43, nil], [2, 46, nil]])
  end

  it "keeps the reference bundle and runners out of the main lockfile and packaged gem" do
    root = File.expand_path("../..", __dir__)
    lockfile = Bundler::LockfileParser.new(File.read(File.join(root, "Gemfile.lock")))
    expect(lockfile.specs.map(&:name) & %w[rails activerecord activemodel activesupport sequel]).to be_empty

    Tempfile.create(["value_record-", ".gem"], __dir__) do |file|
      spec = Gem::Specification.load(File.join(root, "value_record.gemspec"))
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, false, false, file.path)
      end
      package = Gem::Package.new(file.path)
      expect(package.contents.grep(%r{\A(?:reference/|gemfiles/)})).to be_empty
      expect(package.spec.runtime_dependencies.map(&:name).sort).to eq(%w[bigdecimal pg])
    end
  end

  it "normalizes implicit join and subquery aliases without hiding a changed join" do
    sql = <<~SQL
      SELECT users_t0.id FROM (SELECT id FROM users) users_t0
      JOIN users users_t1 ON users_t1.id = users_t0.id
    SQL
    normalize = ReferenceComparison::Normalizer.method(:normalize_sql)
    expect(normalize.call(sql)).to eq(normalize.call(sql.gsub("_t0", "_t3").gsub("_t1", "_t5")))
    expect(normalize.call(sql)).not_to eq(normalize.call(sql.sub("ON users_t1", "ON users_t0")))
  end
end
