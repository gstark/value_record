# frozen_string_literal: true

require "bundler"
require "json"
require "open3"
require "rbconfig"
require "rubygems/package"
require "spec_helper"
require "support/test_database"
require "tempfile"
require "time"
require "value_record"

RSpec.describe "Benchmark invariants and harness" do
  def repo_root
    File.expand_path("..", __dir__)
  end

  def benchmark_files
    Dir.glob(File.join(repo_root, "benchmarks", "*.rb")).sort
  end

  def reference_gemfile_available?
    gemfile = File.join(repo_root, "gemfiles", "reference.gemfile")
    return false unless File.exist?(gemfile)

    _, _, status = Bundler.with_unbundled_env do
      Open3.capture3(
        {"BUNDLE_GEMFILE" => gemfile, "RUBYOPT" => ""},
        RbConfig.ruby,
        "-rbundler",
        "-e",
        'Bundler::Definition.no_lock = true; Bundler.ui.silence { Bundler.setup }; require "active_record"'
      )
    end
    status.success?
  end

  def seed_small_fixture!(connection, companies: 3, users: 20, posts_per_user: 2)
    base_time = Time.utc(2025, 1, 1, 0, 0, 0)
    connection.transaction do
      TestSupport::TestDatabase.reset!(connection)

      company_rows = (1..companies).map do |i|
        ts = (base_time + (i * 60)).iso8601
        "(#{i}, 'Company #{i}', 'company-#{i}', 'Publishing', true, '#{ts}', '#{ts}')"
      end
      connection.exec(<<~SQL)
        INSERT INTO companies (id, name, slug, industry, active, created_at, updated_at)
        VALUES #{company_rows.join(", ")}
      SQL

      user_rows = (1..users).map do |i|
        company_id = ((i - 1) % companies) + 1
        ts = (base_time + (i * 10)).iso8601
        "(#{i}, #{company_id}, 'First#{i}', 'Last#{i}', 'user#{i}@example.test', true, 0, 'Bio #{i}', '#{ts}', '#{ts}')"
      end
      connection.exec(<<~SQL)
        INSERT INTO users (id, company_id, first_name, last_name, email, active, lock_version, bio, created_at, updated_at)
        VALUES #{user_rows.join(", ")}
      SQL

      post_id = 0
      post_rows = []
      (1..users).each do |u|
        (1..posts_per_user).each do |p|
          post_id += 1
          ts = (base_time + (post_id * 5)).iso8601
          post_rows << "(#{post_id}, #{u}, 'Post #{u}-#{p}', 'Body #{u}-#{p}', true, '#{ts}', 0, '#{ts}', '#{ts}')"
        end
      end
      connection.exec(<<~SQL)
        INSERT INTO posts (id, user_id, title, body, published, published_at, lock_version, created_at, updated_at)
        VALUES #{post_rows.join(", ")}
      SQL
    end
  end

  it "passes ruby -wc with zero warnings on all benchmark scripts" do
    files = benchmark_files
    expect(files).not_to be_empty

    files.each do |file|
      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-wc", file)
      expect(status).to be_success, "#{file}: #{stderr}"
      expect(stderr).to be_empty, "#{file}: unexpected warning #{stderr}"
      expect(stdout).to include("Syntax OK")
    end
  end

  it "excludes benchmarks/ from value_record.gemspec and the built gem package" do
    spec = Gem::Specification.load(File.join(repo_root, "value_record.gemspec"))
    expect(spec.files.none? { |path| path.start_with?("benchmarks/") }).to be(true)

    Tempfile.create(["value_record-bench-", ".gem"], repo_root) do |file|
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, false, false, file.path)
      end
      contents = Gem::Package.new(file.path).contents
      expect(contents.none? { |path| path.start_with?("benchmarks/") }).to be(true)
    end
  end

  it "keeps ValueRecord::Record instance public methods minimal with zero persistence methods" do
    columns = %i[id company_id first_name last_name email active lock_version bio created_at updated_at]
    data_class = ::Data.define(*columns)
    company_class = Class.new(ValueRecord::Record) { self.table_name = "companies" }
    post_class = Class.new(ValueRecord::Record) { self.table_name = "posts" }
    stub_const("BenchmarkSpecCompany", company_class)
    stub_const("BenchmarkSpecPost", post_class)

    user_class = Class.new(ValueRecord::Record) do
      self.table_name = "users"
      fields(*columns)
      belongs_to :company, class_name: "BenchmarkSpecCompany", foreign_key: :company_id
      has_many :posts, class_name: "BenchmarkSpecPost", foreign_key: :user_id
    end

    obj_methods = Object.public_instance_methods
    data_methods = (data_class.public_instance_methods - obj_methods).sort
    vr_methods = (user_class.public_instance_methods - obj_methods).sort

    expect(vr_methods - data_methods).to eq(
      %i[association association_loaded? changed? changes loaded_associations new_record? persisted?]
    )
    expect(data_methods - vr_methods).to be_empty

    forbidden = %i[
      save save! update update! destroy destroy! delete reload touch toggle!
      increment! decrement! valid? invalid? errors before_save after_save where find pluck connection
    ]
    expect(user_class.public_instance_methods & forbidden).to be_empty
  end

  it "runs zero per-row schema queries on warm reads across varying row counts" do
    TestSupport::TestDatabase.setup!

    TestSupport::TestDatabase.with_connection do |connection|
      seed_small_fixture!(connection, companies: 3, users: 20, posts_per_user: 2)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = Class.new(ValueRecord::Record) do
        self.table_name = "users"
      end
      user_class.adapter = adapter

      cold = adapter.capture_queries(include_schema: true) { user_class.order(:id).limit(5).to_a }
      expect(cold.application_events.size).to eq(1)
      expect(cold.schema_events.size).to eq(1)

      warm_5 = adapter.capture_queries(include_schema: true) { user_class.order(:id).limit(5).to_a }
      warm_20 = adapter.capture_queries(include_schema: true) { user_class.order(:id).limit(20).to_a }

      expect(warm_5.result.size).to eq(5)
      expect(warm_5.application_events.size).to eq(1)
      expect(warm_5.schema_events.size).to eq(0)

      expect(warm_20.result.size).to eq(20)
      expect(warm_20.application_events.size).to eq(1)
      expect(warm_20.schema_events.size).to eq(0)
    end
  end

  it "runs a constant 3 application queries for preloading across varying row counts below batch limit" do
    TestSupport::TestDatabase.setup!

    TestSupport::TestDatabase.with_connection do |connection|
      seed_small_fixture!(connection, companies: 3, users: 10, posts_per_user: 2)
      adapter = ValueRecord::Adapter.from_connection(connection)

      company_class = Class.new(ValueRecord::Record) { self.table_name = "companies" }
      post_class = Class.new(ValueRecord::Record) { self.table_name = "posts" }
      stub_const("BenchmarkPreloadCompany", company_class)
      stub_const("BenchmarkPreloadPost", post_class)

      user_class = Class.new(ValueRecord::Record) do
        self.table_name = "users"
        belongs_to :company, class_name: "BenchmarkPreloadCompany", foreign_key: :company_id
        has_many :posts, class_name: "BenchmarkPreloadPost", foreign_key: :user_id
      end
      [company_class, user_class, post_class].each { |model| model.adapter = adapter }

      # Warm schema cache across all three tables.
      user_class.includes(:company, :posts).order(:id).limit(2).to_a

      [2, 5, 10].each do |limit|
        captured = adapter.capture_queries(include_schema: true) do
          users = user_class.includes(:company, :posts).order(:id).limit(limit).to_a
          users.each do |user|
            expect(user.association_loaded?(:company)).to be(true)
            expect(user.association_loaded?(:posts)).to be(true)
            expect(user.association(:company)).to be_an_instance_of(company_class)
            expect(user.association(:posts).size).to eq(2)
          end
          users
        end

        expect(captured.result.size).to eq(limit)
        expect(captured.application_events.size).to eq(3)
        expect(captured.schema_events.size).to eq(0)
      end
    end
  end

  it "shares unchanged frozen attributes and baseline across 100 chained #with calls" do
    TestSupport::TestDatabase.setup!

    TestSupport::TestDatabase.with_connection do |connection|
      seed_small_fixture!(connection, companies: 1, users: 1, posts_per_user: 1)
      adapter = ValueRecord::Adapter.from_connection(connection)
      user_class = Class.new(ValueRecord::Record) { self.table_name = "users" }
      user_class.adapter = adapter

      initial = user_class.order(:id).first!
      snapshots = []
      current = initial
      100.times do |i|
        current = current.with(first_name: "Updated #{i}")
        snapshots << current
      end

      expect(snapshots.size).to eq(100)
      expect(snapshots).to all(be_frozen)
      expect(snapshots.all? { |s| s.bio.equal?(initial.bio) }).to be(true)
      expect(snapshots.all? { |s| s.email.equal?(initial.email) }).to be(true)
      expect(snapshots.all? { |s| s.last_name.equal?(initial.last_name) }).to be(true)
      expect(snapshots.all? { |s| s.created_at.equal?(initial.created_at) }).to be(true)
      expect(snapshots.all? { |s| s.updated_at.equal?(initial.updated_at) }).to be(true)

      last = snapshots.last
      expect(last.first_name).to eq("Updated 99")
      expect(last.changes.keys).to eq([:first_name])
      expect(last.changes.fetch(:first_name).first).to equal(initial.first_name)
      expect(last.changed?(:bio)).to be(false)
    end
  end

  it "smoke-runs benchmarks/record_benchmark.rb and emits valid structured output" do
    ar_available = reference_gemfile_available?
    env = {
      "TRIALS" => "1",
      "COMPANIES" => "4",
      "USERS" => "20",
      "READ_LIMIT" => "20",
      "LARGE_READ_LIMIT" => "20",
      "POSTS_PER_USER" => "2",
      "BATCH_SIZE" => "10",
      "READER_ITERS" => "200",
      "INSTANTIATION_ITERS" => "50",
      "POINT_ITERS" => "5",
      "CHAIN_ITERS" => "50",
      "WRITE_ITERS" => "5",
      "BULK_ROWS" => "10",
      "SKIP_AR" => ar_available ? "0" : "1",
      "OUTPUT_JSON" => "1"
    }
    env["VALUE_RECORD_TEST_DB"] = ENV["VALUE_RECORD_TEST_DB"] if ENV["VALUE_RECORD_TEST_DB"]
    env["VALUE_RECORD_TEST_DATABASE_URL"] = ENV["VALUE_RECORD_TEST_DATABASE_URL"] if ENV["VALUE_RECORD_TEST_DATABASE_URL"]

    stdout, stderr, status = Open3.capture3(
      env,
      RbConfig.ruby,
      "-I#{File.join(repo_root, "lib")}",
      "-I#{File.join(repo_root, "spec")}",
      File.join(repo_root, "benchmarks", "record_benchmark.rb")
    )

    expect(status).to be_success, "#{stdout}\n#{stderr}"
    parsed = JSON.parse(stdout)

    expect(parsed.dig("isolation", "main_process_clean")).to be(true)
    expect(parsed.dig("fixture", "users")).to eq(20)
    expect(parsed.dig("fixture", "posts")).to eq(40)
    expect(parsed.dig("fixture", "large_read_limit")).to eq(20)
    expect(parsed.dig("value_record", "method_counts", "value_record", "forbidden_methods_present")).to be_empty
    expect(parsed.dig("value_record", "warm_read", "schema_queries")).to eq(0)
    expect(parsed.dig("value_record", "large_read", "rows")).to eq(20)
    expect(parsed.dig("value_record", "large_read", "schema_queries")).to eq(0)
    expect(parsed.dig("value_record", "hot_reader", "value_record", "application_queries")).to eq(0)
    expect(parsed.dig("value_record", "hot_reader", "value_record", "schema_queries")).to eq(0)
    expect(parsed.dig("value_record", "hot_reader", "data", "allocations", "max")).to eq(0)
    expect(parsed.dig("value_record", "instantiation", "value_record", "application_queries")).to eq(0)
    expect(parsed.dig("value_record", "point_and_chain", "find", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "point_and_chain", "first", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "point_and_chain", "take", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "point_and_chain", "lazy_chain", "application_queries")).to eq(0)
    expect(parsed.dig("value_record", "writes", "create", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "writes", "update", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "writes", "delete", "application_queries")).to eq(5)
    expect(parsed.dig("value_record", "writes", "transaction", "application_queries")).to eq(0)
    expect(parsed.dig("value_record", "writes", "insert_all", "application_queries")).to eq(1)
    expect(parsed.dig("value_record", "writes", "insert_all", "rows")).to eq(10)
    expect(parsed.dig("value_record", "writes", "post_write_user_count")).to eq(20)
    expect(parsed.dig("value_record", "batching", "bounded", "application_queries")).to eq(2)
    expect(parsed.fetch("invariants").keys).to include(
      "zero_sql_hot_attribute_reader",
      "zero_sql_lazy_relation_chaining",
      "single_query_point_lookups",
      "single_query_writes_and_bulk_insert",
      "writes_preserve_fixture_count"
    )
    expect(parsed.fetch("invariants").values).to all(be(true))

    if ar_available
      expect(parsed.dig("active_record", "version")).to eq("8.1.4.1")
      expect(parsed.dig("active_record", "warm_read", "application_queries")).to eq(1)
      expect(parsed.dig("active_record", "large_read", "rows")).to eq(20)
      expect(parsed.dig("active_record", "hot_reader", "iterations")).to eq(200)
      expect(parsed.dig("active_record", "instantiation", "application_queries")).to eq(0)
      expect(parsed.dig("active_record", "point_and_chain", "find", "application_queries")).to eq(5)
      expect(parsed.dig("active_record", "point_and_chain", "lazy_chain", "application_queries")).to eq(0)
      expect(parsed.dig("active_record", "writes", "create", "application_queries")).to eq(5)
      expect(parsed.dig("active_record", "writes", "update", "application_queries")).to eq(5)
      expect(parsed.dig("active_record", "writes", "destroy", "application_queries")).to eq(5)
      expect(parsed.dig("active_record", "writes", "delete", "application_queries")).to eq(5)
      expect(parsed.dig("active_record", "writes", "insert_all", "application_queries")).to eq(1)
    else
      expect(parsed["active_record"]).to be_nil
    end
  end
end
