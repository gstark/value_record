# frozen_string_literal: true

require "bundler"
require "json"
require "objspace"
require "open3"
require "optparse"
require "rbconfig"
require "support/test_database"
require "time"
require "value_record"

module ValueRecordBenchmarks
  ROOT = File.expand_path("..", __dir__)
  USER_COLUMNS = %i[
    id
    company_id
    first_name
    last_name
    email
    active
    lock_version
    bio
    created_at
    updated_at
  ].freeze
  FORBIDDEN_INSTANCE_METHODS = %i[
    after_save
    before_save
    connection
    decrement!
    delete
    destroy
    destroy!
    errors
    find
    increment!
    invalid?
    pluck
    reload
    save
    save!
    toggle!
    touch
    update
    update!
    valid?
    where
  ].freeze
  FORBIDDEN_FEATURE_PATTERN = %r{/(?:rails|active_?(?:record|model|support)|sequel)(?:/|\.rb|-[0-9])}
  FORBIDDEN_GEMS = %w[rails activerecord activemodel activesupport sequel].freeze
  INDUSTRIES = %w[Publishing Analytics Infrastructure Finance Logistics].freeze

  DataUser = ::Data.define(*USER_COLUMNS)

  class BenchCompany < ValueRecord::Record
    self.table_name = "companies"
    has_many :users, class_name: "ValueRecordBenchmarks::BenchUser", foreign_key: :company_id
  end

  class BenchUser < ValueRecord::Record
    self.table_name = "users"
    belongs_to :company, class_name: "ValueRecordBenchmarks::BenchCompany", foreign_key: :company_id
    has_many :posts, class_name: "ValueRecordBenchmarks::BenchPost", foreign_key: :user_id
  end

  class BenchPost < ValueRecord::Record
    self.table_name = "posts"
    belongs_to :user, class_name: "ValueRecordBenchmarks::BenchUser", foreign_key: :user_id
  end

  class Runner
    def self.parse_options(argv = ARGV, env = ENV)
      options = {
        database: env.fetch("VALUE_RECORD_TEST_DB", "value_record_test"),
        trials: Integer(env.fetch("TRIALS", "5"), 10),
        companies: Integer(env.fetch("COMPANIES", "10"), 10),
        users: Integer(env.fetch("USERS", "200"), 10),
        posts_per_user: Integer(env.fetch("POSTS_PER_USER", "3"), 10),
        batch_size: Integer(env.fetch("BATCH_SIZE", "50"), 10),
        skip_ar: env["SKIP_AR"] == "1",
        json: env["OUTPUT_JSON"] == "1"
      }

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: ruby -Ilib -Ispec benchmarks/record_benchmark.rb [options]"
        opts.on("--database NAME", "PostgreSQL test database name") { |v| options[:database] = v }
        opts.on("--trials N", Integer, "Number of steady-state trials (default: 5)") { |v| options[:trials] = v }
        opts.on("--companies N", Integer, "Number of companies to seed (default: 10)") { |v| options[:companies] = v }
        opts.on("--users N", Integer, "Number of users to seed (default: 200)") { |v| options[:users] = v }
        opts.on("--posts-per-user N", Integer, "Number of posts per user (default: 3)") { |v| options[:posts_per_user] = v }
        opts.on("--batch-size N", Integer, "Batch size for find_in_batches (default: 50)") { |v| options[:batch_size] = v }
        opts.on("--skip-ar", "Skip the isolated Active Record comparison subprocess") { options[:skip_ar] = true }
        opts.on("--json", "Emit JSON instead of formatted text") { options[:json] = true }
      end
      parser.parse!(argv.dup)

      validate_options!(options)
      options
    end

    def self.validate_options!(options)
      %i[trials companies users posts_per_user batch_size].each do |key|
        unless options[key].is_a?(Integer) && options[key].positive?
          raise ArgumentError, "#{key} must be a positive integer"
        end
      end
    end

    def initialize(options)
      @database = options.fetch(:database)
      @trials = options.fetch(:trials)
      @companies = options.fetch(:companies)
      @users = options.fetch(:users)
      @posts_per_user = options.fetch(:posts_per_user)
      @batch_size = options.fetch(:batch_size)
      @skip_ar = options.fetch(:skip_ar)
      @preload_limits = build_preload_limits(@users)
    end

    def run
      assert_main_process_isolation!
      pg_version = prepare_database!

      vr_startup = measure_value_record_require
      vr_metrics = measure_value_record
      ar_metrics = @skip_ar ? nil : run_active_record_worker

      invariants = evaluate_invariants(vr_metrics, ar_metrics)

      {
        environment: {
          ruby_version: RUBY_VERSION,
          ruby_description: RUBY_DESCRIPTION,
          postgres_version: pg_version,
          value_record_version: ValueRecord::VERSION,
          active_record_version: ar_metrics&.dig("version"),
          platform: RUBY_PLATFORM,
          trials: @trials
        },
        fixture: {
          companies: @companies,
          users: @users,
          posts_per_user: @posts_per_user,
          posts: @users * @posts_per_user,
          batch_size: @batch_size,
          preload_limits: @preload_limits
        },
        isolation: {
          main_process_clean: true
        },
        value_record: vr_metrics.merge(
          startup: vr_metrics[:startup].merge(vr_startup)
        ),
        active_record: ar_metrics,
        invariants: invariants
      }
    end

    private

    def build_preload_limits(user_count)
      defaults = [10, 50, 200].select { |limit| limit <= user_count }
      return defaults if defaults.size == 3

      [
        [2, user_count].min,
        [user_count / 2, 1].max,
        user_count
      ].uniq.sort
    end

    def assert_main_process_isolation!
      loaded_features = $LOADED_FEATURES.grep(FORBIDDEN_FEATURE_PATTERN)
      loaded_gems = Gem.loaded_specs.keys & FORBIDDEN_GEMS
      return if loaded_features.empty? && loaded_gems.empty?

      raise "Unexpected Active Record / Rails / Sequel dependency loaded in main process: " \
            "features=#{loaded_features.inspect} gems=#{loaded_gems.inspect}"
    end

    def prepare_database!
      TestSupport::TestDatabase.setup!(@database)
      TestSupport::TestDatabase.with_connection(@database) do |conn|
        pg_version = conn.exec("SHOW server_version").getvalue(0, 0)
        seed_fixture!(conn)
        pg_version
      end
    end

    def seed_fixture!(conn)
      base_time = Time.utc(2025, 1, 1, 0, 0, 0)

      conn.transaction do
        TestSupport::TestDatabase.reset!(conn)

        company_values = (1..@companies).map do |i|
          ts = (base_time + (i * 60)).iso8601
          industry = INDUSTRIES[(i - 1) % INDUSTRIES.size]
          active = (i % 5 != 0)
          "(#{i}, 'Company #{i}', 'company-#{i}', '#{industry}', #{active}, '#{ts}', '#{ts}')"
        end
        conn.exec(<<~SQL)
          INSERT INTO companies (id, name, slug, industry, active, created_at, updated_at)
          VALUES #{company_values.join(",\n")}
        SQL

        user_values = (1..@users).map do |i|
          company_id = ((i - 1) % @companies) + 1
          ts = (base_time + (i * 10)).iso8601
          active = (i % 4 != 0)
          bio = "Biography for user #{i} working on deterministic record benchmarks."
          "(#{i}, #{company_id}, 'First#{i}', 'Last#{i}', 'user#{i}@example.test', #{active}, 0, '#{bio}', '#{ts}', '#{ts}')"
        end
        conn.exec(<<~SQL)
          INSERT INTO users (id, company_id, first_name, last_name, email, active, lock_version, bio, created_at, updated_at)
          VALUES #{user_values.join(",\n")}
        SQL

        post_id = 0
        post_values = []
        (1..@users).each do |u|
          (1..@posts_per_user).each do |p|
            post_id += 1
            ts = (base_time + (post_id * 5)).iso8601
            published = p.odd?
            published_at = published ? "'#{ts}'" : "NULL"
            body = "Deterministic body content for user #{u} post #{p}."
            post_values << "(#{post_id}, #{u}, 'Post #{u}-#{p}', '#{body}', #{published}, #{published_at}, 0, '#{ts}', '#{ts}')"
          end
        end
        conn.exec(<<~SQL)
          INSERT INTO posts (id, user_id, title, body, published, published_at, lock_version, created_at, updated_at)
          VALUES #{post_values.join(",\n")}
        SQL

        conn.exec("SELECT setval(pg_get_serial_sequence('companies', 'id'), #{@companies}, true)")
        conn.exec("SELECT setval(pg_get_serial_sequence('users', 'id'), #{@users}, true)")
        conn.exec("SELECT setval(pg_get_serial_sequence('posts', 'id'), #{post_id}, true)")
      end
    end

    def measure_value_record_require
      script = <<~RUBY
        require "json"
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        require "value_record"
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        puts JSON.generate(
          require_ms: ((end_ns - start_ns) / 1_000_000.0).round(3),
          require_allocations: alloc_after - alloc_before
        )
      RUBY

      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-I#{File.join(ROOT, "lib")}", "-e", script)
      end
      raise "ValueRecord startup measurement failed: #{stderr}" unless status.success?

      parsed = JSON.parse(stdout)
      {
        require_ms: parsed.fetch("require_ms"),
        require_allocations: parsed.fetch("require_allocations")
      }
    end

    def measure_value_record
      TestSupport::TestDatabase.with_connection(@database) do |conn|
        adapter = ValueRecord::Adapter.from_connection(conn)
        [BenchCompany, BenchUser, BenchPost].each do |model|
          model.adapter = adapter
          model.schema_cache = nil
          model.query_executor = nil
          model.predicate_builder = nil
        end

        cold_read = adapter.capture_queries(include_schema: true) do
          BenchUser.order(:id).to_a
        end
        cold_preload = adapter.capture_queries(include_schema: true) do
          BenchUser.includes(:company, :posts).order(:id).limit(@preload_limits.first).to_a
        end

        raw_rows = cold_read.result.map(&:to_h)
        method_counts = measure_method_counts

        # Warm pluck and batching code paths before timed steady-state trials.
        BenchUser.order(:id).pluck(:id, :email)
        BenchUser.limit(@users).find_in_batches(batch_size: @batch_size) {}
        BenchUser.find_in_batches(batch_size: @batch_size) {}
        raw_rows.map { |row| DataUser.new(**row) }

        data_baseline = measure_data_construction(raw_rows)
        warm_read = measure_vr_trials(adapter) { BenchUser.order(:id).to_a }
        warm_pluck = measure_vr_trials(adapter) { BenchUser.order(:id).pluck(:id, :email) }

        warm_read_memory = measure_retained_memory { BenchUser.order(:id).to_a }
        warm_pluck_memory = measure_retained_memory { BenchUser.order(:id).pluck(:id, :email) }

        sample_vr = cold_read.result.first
        sample_data = DataUser.new(**sample_vr.to_h)
        with_chains = {
          chain_10: {
            data: measure_with_chain(sample_data, 10, value_record: false),
            value_record: measure_with_chain(sample_vr, 10, value_record: true)
          },
          chain_100: {
            data: measure_with_chain(sample_data, 100, value_record: false),
            value_record: measure_with_chain(sample_vr, 100, value_record: true)
          }
        }

        batch_bounded = measure_vr_batch_trials(adapter, bounded: true)
        batch_unbounded = measure_vr_batch_trials(adapter, bounded: false)

        preloads = @preload_limits.each_with_object({}) do |limit, map|
          BenchUser.includes(:company, :posts).order(:id).limit(limit).to_a
          map[limit.to_s] = measure_vr_preload_trials(adapter, limit: limit)
        end

        {
          startup: {
            cold_read_application_queries: cold_read.application_events.size,
            cold_read_schema_queries: cold_read.schema_events.size,
            cold_preload_application_queries: cold_preload.application_events.size,
            cold_preload_schema_queries: cold_preload.schema_events.size
          },
          method_counts: method_counts,
          data_baseline: data_baseline,
          warm_read: warm_read.merge(memory: warm_read_memory),
          warm_pluck: warm_pluck.merge(memory: warm_pluck_memory),
          with_chains: with_chains,
          batching: {
            bounded: batch_bounded,
            unbounded: batch_unbounded
          },
          preloading: preloads
        }
      end
    end

    def measure_method_counts
      obj_methods = Object.public_instance_methods
      data_own = DataUser.public_instance_methods(false)
      data_non_obj = (DataUser.public_instance_methods - obj_methods).sort
      vr_own = BenchUser.public_instance_methods(false)
      vr_non_obj = (BenchUser.public_instance_methods - obj_methods).sort
      vr_base_own = ValueRecord::Record.public_instance_methods(false).sort
      forbidden_present = (BenchUser.public_instance_methods & FORBIDDEN_INSTANCE_METHODS).sort

      {
        data: {
          own_public_instance_methods: data_own.size,
          non_object_public_instance_methods: data_non_obj.size,
          total_public_instance_methods: DataUser.public_instance_methods.size
        },
        value_record: {
          own_public_instance_methods: vr_own.size,
          base_class_public_instance_methods: vr_base_own.size,
          non_object_public_instance_methods: vr_non_obj.size,
          total_public_instance_methods: BenchUser.public_instance_methods.size,
          delta_over_data: (vr_non_obj - data_non_obj).map(&:to_s),
          missing_from_data: (data_non_obj - vr_non_obj).map(&:to_s),
          forbidden_methods_present: forbidden_present.map(&:to_s)
        }
      }
    end

    def measure_data_construction(raw_rows)
      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        built = raw_rows.map { |row| DataUser.new(**row) }
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        raise "Unexpected DataUser count" unless built.size == raw_rows.size

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      memory = measure_retained_memory { raw_rows.map { |row| DataUser.new(**row) } }

      summarize_metric(
        row_count: raw_rows.size,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: 0,
        schema_queries: 0
      ).merge(memory: memory)
    end

    def measure_vr_trials(adapter)
      times_ms = []
      allocations = []
      row_count = 0
      application_queries = nil
      schema_queries = nil

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = adapter.capture_queries(include_schema: true) { yield }
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        row_count = captured.result.size
        application_queries = captured.application_events.size
        schema_queries = captured.schema_events.size
        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_metric(
        row_count: row_count,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: application_queries,
        schema_queries: schema_queries
      )
    end

    def measure_with_chain(initial, steps, value_record:)
      names = Array.new(steps) { |i| "Updated #{i}".freeze }
      times_ms = []
      allocations = []
      shared_unchanged = true
      baseline_preserved = true

      # Warm up one chain outside timed trials.
      warm = initial
      names.each { |name| warm = warm.with(first_name: name) }

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        snapshots = Array.new(steps)
        current = initial
        steps.times do |i|
          current = current.with(first_name: names[i])
          snapshots[i] = current
        end
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        last = snapshots.last
        shared_unchanged &&= last.bio.equal?(initial.bio) &&
          last.email.equal?(initial.email) &&
          last.last_name.equal?(initial.last_name) &&
          last.created_at.equal?(initial.created_at) &&
          last.updated_at.equal?(initial.updated_at)

        if value_record
          baseline_preserved &&= last.changes.keys == [:first_name] &&
            last.changes.fetch(:first_name).first.equal?(initial.first_name) &&
            !last.changed?(:bio)
        end

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      memory = measure_retained_memory do
        snapshots = Array.new(steps)
        current = initial
        steps.times do |i|
          current = current.with(first_name: names[i])
          snapshots[i] = current
        end
        snapshots
      end

      sorted_times = times_ms.sort
      sorted_allocs = allocations.sort
      median_alloc = median(sorted_allocs)

      {
        steps: steps,
        latency_ms: {
          min: sorted_times.first.round(3),
          median: median(sorted_times).round(3),
          max: sorted_times.last.round(3)
        },
        allocations: {
          min: sorted_allocs.first,
          median: median_alloc.round(1),
          max: sorted_allocs.last,
          per_with_median: (median_alloc.to_f / steps).round(1)
        },
        retained_bytes: memory[:retained_bytes],
        retained_bytes_per_snapshot: memory[:retained_bytes_per_row],
        shared_unchanged_attributes: shared_unchanged,
        baseline_preserved: value_record ? baseline_preserved : nil
      }
    end

    def measure_vr_batch_trials(adapter, bounded:)
      times_ms = []
      allocations = []
      row_count = 0
      batch_count = 0
      application_queries = nil
      schema_queries = nil

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = adapter.capture_queries(include_schema: true) do
          batches = 0
          rows = 0
          relation = bounded ? BenchUser.limit(@users) : BenchUser.all
          relation.find_in_batches(batch_size: @batch_size) do |batch|
            batches += 1
            rows += batch.size
          end
          {batches: batches, rows: rows}
        end
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        batch_count = captured.result[:batches]
        row_count = captured.result[:rows]
        application_queries = captured.application_events.size
        schema_queries = captured.schema_events.size
        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      peak_live = measure_vr_peak_live_records(bounded: bounded)

      summarize_metric(
        row_count: row_count,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: application_queries,
        schema_queries: schema_queries
      ).merge(
        batch_size: @batch_size,
        batch_count: batch_count,
        peak_live_records: peak_live
      )
    end

    def measure_vr_peak_live_records(bounded:)
      GC.start(full_mark: true, immediate_sweep: true)
      baseline_live = ObjectSpace.each_object(BenchUser).count
      peak_delta = 0
      relation = bounded ? BenchUser.limit(@users) : BenchUser.all
      relation.find_in_batches(batch_size: @batch_size) do |batch|
        GC.start(full_mark: true, immediate_sweep: true)
        live_delta = [ObjectSpace.each_object(BenchUser).count - baseline_live, 0].max
        peak_delta = live_delta if live_delta > peak_delta
        # Keep batch referenced until after live count.
        batch.size
      end
      peak_delta
    end

    def measure_vr_preload_trials(adapter, limit:)
      times_ms = []
      allocations = []
      row_count = 0
      post_count = 0
      all_loaded = true
      application_queries = nil
      schema_queries = nil

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = adapter.capture_queries(include_schema: true) do
          users = BenchUser.includes(:company, :posts).order(:id).limit(limit).to_a
          loaded_posts = users.sum { |user| user.association(:posts).size }
          loaded_ok = users.all? do |user|
            user.association_loaded?(:company) &&
              user.association_loaded?(:posts) &&
              !user.association(:company).nil?
          end
          {users: users, loaded_posts: loaded_posts, loaded_ok: loaded_ok}
        end
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        row_count = captured.result[:users].size
        post_count = captured.result[:loaded_posts]
        all_loaded &&= captured.result[:loaded_ok]
        application_queries = captured.application_events.size
        schema_queries = captured.schema_events.size
        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      memory = measure_retained_memory { BenchUser.includes(:company, :posts).order(:id).limit(limit).to_a }

      summarize_metric(
        row_count: row_count,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: application_queries,
        schema_queries: schema_queries
      ).merge(
        limit: limit,
        loaded_posts: post_count,
        associations_loaded: all_loaded,
        memory: memory
      )
    end

    def run_active_record_worker
      gemfile = File.join(ROOT, "gemfiles", "reference.gemfile")
      worker = File.join(ROOT, "benchmarks", "active_record_bench_worker.rb")
      payload = JSON.generate(
        database: @database,
        trials: @trials,
        batch_size: @batch_size,
        preload_limits: @preload_limits
      )
      env = {"BUNDLE_GEMFILE" => gemfile, "RUBYOPT" => ""}
      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(env, RbConfig.ruby, "-I#{File.join(ROOT, "spec")}", "-I#{ROOT}", worker, payload)
      end
      raise "Active Record benchmark worker failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end

    def evaluate_invariants(vr_metrics, ar_metrics)
      vr_methods = vr_metrics[:method_counts][:value_record]
      preload_app_counts = vr_metrics[:preloading].values.map { |entry| entry[:application_queries] }
      preload_schema_counts = vr_metrics[:preloading].values.map { |entry| entry[:schema_queries] }
      expected_bounded_queries = (@users.to_f / @batch_size).ceil

      invariants = {
        zero_forbidden_instance_methods: vr_methods[:forbidden_methods_present].empty?,
        zero_warm_read_schema_queries: vr_metrics[:warm_read][:schema_queries].zero? &&
          vr_metrics[:warm_pluck][:schema_queries].zero?,
        zero_warm_batch_schema_queries: vr_metrics[:batching][:bounded][:schema_queries].zero? &&
          vr_metrics[:batching][:unbounded][:schema_queries].zero?,
        constant_preload_queries: preload_app_counts.uniq == [3] && preload_schema_counts.all?(&:zero?),
        bounded_batch_query_count: vr_metrics[:batching][:bounded][:application_queries] == expected_bounded_queries,
        bounded_batch_peak_live_records: vr_metrics[:batching][:bounded][:peak_live_records] <= (@batch_size + 5),
        with_chain_structural_sharing: vr_metrics[:with_chains][:chain_10][:value_record][:shared_unchanged_attributes] &&
          vr_metrics[:with_chains][:chain_100][:value_record][:shared_unchanged_attributes] &&
          vr_metrics[:with_chains][:chain_10][:value_record][:baseline_preserved] &&
          vr_metrics[:with_chains][:chain_100][:value_record][:baseline_preserved]
      }

      if ar_metrics
        ar_preload_counts = ar_metrics.fetch("preloading").values.map { |entry| entry.fetch("application_queries") }
        invariants[:ar_constant_preload_queries] = ar_preload_counts.uniq == [3]
      end

      invariants
    end

    def measure_retained_memory
      2.times { GC.start(full_mark: true, immediate_sweep: true) }
      before = ObjectSpace.memsize_of_all
      retained = yield
      2.times { GC.start(full_mark: true, immediate_sweep: true) }
      after = ObjectSpace.memsize_of_all

      count = retained.size
      delta = [after - before, 0].max
      shallow = retained.empty? ? 0 : ObjectSpace.memsize_of(retained.first)
      {
        retained_bytes: delta,
        retained_bytes_per_row: count.positive? ? (delta.to_f / count).round(1) : 0.0,
        shallow_instance_bytes: shallow
      }
    end

    def summarize_metric(row_count:, times_ms:, allocations:, application_queries:, schema_queries:)
      sorted_times = times_ms.sort
      sorted_allocs = allocations.sort
      median_ms = median(sorted_times)
      median_alloc = median(sorted_allocs)
      {
        rows: row_count,
        application_queries: application_queries,
        schema_queries: schema_queries,
        latency_ms: {
          min: sorted_times.first.round(3),
          median: median_ms.round(3),
          max: sorted_times.last.round(3)
        },
        rows_per_sec_median: median_ms.positive? ? ((row_count / median_ms) * 1000.0).round(1) : 0.0,
        allocations: {
          min: sorted_allocs.first,
          median: median_alloc.round(1),
          max: sorted_allocs.last,
          per_row_median: row_count.positive? ? (median_alloc.to_f / row_count).round(1) : 0.0
        }
      }
    end

    def median(sorted)
      mid = sorted.length / 2
      if sorted.length.odd?
        sorted[mid]
      else
        (sorted[mid - 1] + sorted[mid]) / 2.0
      end
    end
  end

  module Formatter
    extend self

    def format_text(report)
      env = report[:environment]
      fix = report[:fixture]
      vr = report[:value_record]
      ar = report[:active_record]

      lines = []
      lines << "ValueRecord Benchmark Report"
      lines << "============================"
      lines << "Ruby: #{env[:ruby_description]}"
      lines << "PostgreSQL: #{env[:postgres_version]}"
      lines << "ValueRecord: #{env[:value_record_version]}"
      lines << "ActiveRecord: #{env[:active_record_version] || "skipped (SKIP_AR=1)"}"
      lines << "Fixture: #{fix[:companies]} companies, #{fix[:users]} users, #{fix[:posts]} posts (#{fix[:posts_per_user]}/user), batch_size=#{fix[:batch_size]}, trials=#{env[:trials]}"
      lines << ""

      lines << "1. Startup & Cold Costs"
      lines << format_table(
        ["Engine", "Require (ms)", "Require allocs", "Cold read (app/schema)", "Cold preload (app/schema)"],
        startup_rows(vr, ar)
      )
      lines << ""

      lines << "2. Public Instance Method Surface (10-column User model)"
      lines << format_table(
        ["Class", "Own (false)", "Non-Object", "Total", "Forbidden persistence"],
        method_rows(vr, ar)
      )
      delta = vr[:method_counts][:value_record][:delta_over_data]
      lines << "ValueRecord - ::Data delta (+#{delta.size}): #{delta.join(", ")}"
      lines << ""

      lines << "3. Warm Reads, Pluck & ::Data Baseline (N=#{fix[:users]} users)"
      lines << format_table(
        ["Workload", "Queries (app/sch)", "Latency ms (min/med/max)", "Rows/s", "Allocs/row", "Retained B/row", "Shallow B"],
        read_rows(vr, ar)
      )
      lines << ""

      lines << "4. Repeated #with Chains (::Data vs ValueRecord::Record)"
      lines << format_table(
        ["Workload", "Latency ms (min/med/max)", "Allocs (med)", "Allocs/with", "Retained B", "B/snapshot", "Shared attrs"],
        with_chain_rows(vr)
      )
      lines << ""

      lines << "5. Keyset Batching (find_in_batches, batch_size=#{fix[:batch_size]})"
      lines << format_table(
        ["Workload", "Batches", "Queries (app/sch)", "Latency ms (min/med/max)", "Allocs/row", "Peak live"],
        batch_rows(vr, ar)
      )
      lines << ""

      lines << "6. Explicit Preloading (includes(:company, :posts) below batch limit)"
      lines << format_table(
        ["Workload", "Users/Posts", "Queries (app/sch)", "Latency ms (min/med/max)", "Allocs/user", "Retained B/user"],
        preload_rows(vr, ar, fix[:preload_limits])
      )
      lines << ""

      lines << "7. Invariants"
      report[:invariants].each do |name, passed|
        lines << "  [#{passed ? "PASS" : "FAIL"}] #{name}"
      end

      lines.join("\n")
    end

    private

    def startup_rows(vr, ar)
      rows = [[
        "ValueRecord",
        vr[:startup][:require_ms],
        vr[:startup][:require_allocations],
        "#{vr[:startup][:cold_read_application_queries]}/#{vr[:startup][:cold_read_schema_queries]}",
        "#{vr[:startup][:cold_preload_application_queries]}/#{vr[:startup][:cold_preload_schema_queries]}"
      ]]
      if ar
        st = ar.fetch("startup")
        rows << [
          "ActiveRecord #{ar.fetch("version")}",
          st.fetch("require_ms"),
          st.fetch("require_allocations"),
          "#{st.fetch("cold_read_application_queries")}/#{st.fetch("cold_read_schema_queries")}",
          "#{st.fetch("cold_preload_application_queries")}/#{st.fetch("cold_preload_schema_queries")}"
        ]
      end
      rows
    end

    def method_rows(vr, ar)
      data_m = vr[:method_counts][:data]
      vr_m = vr[:method_counts][:value_record]
      rows = [
        ["::Data (10 fields)", data_m[:own_public_instance_methods], data_m[:non_object_public_instance_methods], data_m[:total_public_instance_methods], 0],
        ["ValueRecord::Record", vr_m[:own_public_instance_methods], vr_m[:non_object_public_instance_methods], vr_m[:total_public_instance_methods], vr_m[:forbidden_methods_present].size]
      ]
      if ar
        ar_m = ar.fetch("method_counts")
        rows << [
          "ActiveRecord #{ar.fetch("version")}",
          ar_m.fetch("own_public_instance_methods"),
          ar_m.fetch("non_object_public_instance_methods"),
          ar_m.fetch("total_public_instance_methods"),
          "n/a"
        ]
      end
      rows
    end

    def read_rows(vr, ar)
      rows = [
        read_row("::Data baseline", vr[:data_baseline]),
        read_row("ValueRecord read", vr[:warm_read]),
        read_row("ValueRecord pluck", vr[:warm_pluck])
      ]
      if ar
        rows << read_row_json("ActiveRecord read", ar.fetch("warm_read"))
        rows << read_row_json("ActiveRecord pluck", ar.fetch("warm_pluck"))
      end
      rows
    end

    def read_row(label, m)
      lat = m[:latency_ms]
      mem = m[:memory]
      [
        label,
        "#{m[:application_queries]}/#{m[:schema_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:rows_per_sec_median]),
        format("%.1f", m[:allocations][:per_row_median]),
        format("%.1f", mem[:retained_bytes_per_row]),
        mem[:shallow_instance_bytes]
      ]
    end

    def read_row_json(label, m)
      lat = m.fetch("latency_ms")
      mem = m.fetch("memory")
      [
        label,
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.1f", m.fetch("rows_per_sec_median")),
        format("%.1f", m.fetch("allocations").fetch("per_row_median")),
        format("%.1f", mem.fetch("retained_bytes_per_row")),
        mem.fetch("shallow_instance_bytes")
      ]
    end

    def with_chain_rows(vr)
      [[:chain_10, "10x"], [:chain_100, "100x"]].flat_map do |key, label|
        entry = vr[:with_chains][key]
        [
          with_chain_row("::Data #{label} #with", entry[:data]),
          with_chain_row("ValueRecord #{label} #with", entry[:value_record])
        ]
      end
    end

    def with_chain_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:allocations][:median]),
        format("%.1f", m[:allocations][:per_with_median]),
        m[:retained_bytes],
        format("%.1f", m[:retained_bytes_per_snapshot]),
        m[:shared_unchanged_attributes]
      ]
    end

    def batch_rows(vr, ar)
      rows = [
        batch_row("ValueRecord bounded", vr[:batching][:bounded]),
        batch_row("ValueRecord unbounded", vr[:batching][:unbounded])
      ]
      if ar
        rows << batch_row_json("ActiveRecord bounded", ar.fetch("batching").fetch("bounded"))
        rows << batch_row_json("ActiveRecord unbounded", ar.fetch("batching").fetch("unbounded"))
      end
      rows
    end

    def batch_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        m[:batch_count],
        "#{m[:application_queries]}/#{m[:schema_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:allocations][:per_row_median]),
        m[:peak_live_records]
      ]
    end

    def batch_row_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        m.fetch("batch_count"),
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.1f", m.fetch("allocations").fetch("per_row_median")),
        m.fetch("peak_live_records")
      ]
    end

    def preload_rows(vr, ar, limits)
      limits.flat_map do |limit|
        key = limit.to_s
        vr_entry = vr[:preloading].fetch(key)
        rows = [preload_row("ValueRecord limit(#{limit})", vr_entry)]
        if ar
          ar_entry = ar.fetch("preloading").fetch(key)
          rows << preload_row_json("ActiveRecord limit(#{limit})", ar_entry)
        end
        rows
      end
    end

    def preload_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        "#{m[:rows]}/#{m[:loaded_posts]}",
        "#{m[:application_queries]}/#{m[:schema_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:allocations][:per_row_median]),
        format("%.1f", m[:memory][:retained_bytes_per_row])
      ]
    end

    def preload_row_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        "#{m.fetch("rows")}/#{m.fetch("loaded_posts")}",
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.1f", m.fetch("allocations").fetch("per_row_median")),
        format("%.1f", m.fetch("memory").fetch("retained_bytes_per_row"))
      ]
    end

    def format_latency(min, med, max)
      format("%.3f / %.3f / %.3f", min, med, max)
    end

    def format_table(headers, rows)
      string_rows = rows.map { |row| row.map(&:to_s) }
      widths = headers.each_with_index.map do |header, i|
        ([header.length] + string_rows.map { |row| row[i].length }).max
      end
      header_line = headers.each_with_index.map { |h, i| h.ljust(widths[i]) }.join(" | ")
      sep_line = widths.map { |w| "-" * w }.join("-+-")
      body = string_rows.map do |row|
        row.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join(" | ")
      end
      ([header_line, sep_line] + body).join("\n")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = ValueRecordBenchmarks::Runner.parse_options
  report = ValueRecordBenchmarks::Runner.new(options).run
  if options[:json]
    puts JSON.pretty_generate(report)
  else
    puts ValueRecordBenchmarks::Formatter.format_text(report)
  end
  abort "One or more benchmark invariants failed" unless report[:invariants].values.all?
end
