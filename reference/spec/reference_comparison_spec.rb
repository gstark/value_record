# frozen_string_literal: true

require "bundler"
require "rubygems/package"
require "securerandom"
require "spec_helper"
require "tempfile"
require File.expand_path("../comparator", __dir__)

RSpec.describe ReferenceComparison::Comparator do
  def run_pair(name, **options)
    database = "value_record_test_ref_#{SecureRandom.hex(6)}"
    described_class.run_pair(name, database_name: database, **options)
  ensure
    TestSupport::TestDatabase.drop!(database)
  end

  it "runs Active Record 8.1.4.1 separately from a Rails-free ValueRecord" do
    result = run_pair(:find_user_42)
    expect(result.reference).to include("engine" => "active_record", "version" => "8.1.4.1")
    expect(result.candidate).to include("engine" => "value_record", "rails_loaded" => false)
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

  it "reports Ari Patel as the extra row when the email predicate is omitted" do
    result = run_pair(:mismatched_predicate_probe)
    expect(result).not_to be_match
    expect(result.differences).to match([{
      field: :rows, index: 2, reference: nil,
      candidate: a_hash_including(
        "id" => {"type" => "Integer", "value" => 45},
        "first_name" => {"type" => "String", "value" => "Ari"},
        "last_name" => {"type" => "String", "value" => "Patel"},
        "email" => {"type" => "NilClass", "value" => nil}
      )
    }])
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
      "error" => nil, "query_count" => 1, "queries" => [{"binds" => [integer, float]}],
      "rows" => [{"id" => integer}, {"id" => float}]
    }
    candidate = {
      "error" => {"kind" => "record_not_found"}, "query_count" => 2,
      "queries" => [{"binds" => [float, integer]}, {"binds" => []}],
      "rows" => reference.fetch("rows").reverse
    }
    result = described_class.compare(reference, candidate)
    expect(result.differences).to eq([
      {field: :error, reference: nil, candidate: "record_not_found"},
      {field: :query_count, reference: 1, candidate: 2},
      {field: :binds, index: 0, reference: [integer, float], candidate: [float, integer]},
      {field: :binds, index: 1, reference: nil, candidate: []},
      {field: :rows, index: 0, reference: {"id" => integer}, candidate: {"id" => float}},
      {field: :rows, index: 1, reference: {"id" => float}, candidate: {"id" => integer}}
    ])
  end

  it "allows a named candidate override and reports missing rows with their indexes" do
    result = run_pair(:active_users_with_email, candidate_query: :find_user_42)
    expect(result.reference.fetch("query_name")).to eq("active_users_with_email")
    expect(result.candidate.fetch("query_name")).to eq("find_user_42")
    missing = result.differences.select { |diff| diff[:field] == :rows }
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
      expect(package.spec.runtime_dependencies.map(&:name)).to eq(["pg"])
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
