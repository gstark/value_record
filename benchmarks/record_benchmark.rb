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

    scope :active, -> { where(active: true) }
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
        users: Integer(env.fetch("USERS", "1000"), 10),
        read_limit: Integer(env.fetch("READ_LIMIT", "200"), 10),
        large_read_limit: Integer(env.fetch("LARGE_READ_LIMIT", "1000"), 10),
        posts_per_user: Integer(env.fetch("POSTS_PER_USER", "3"), 10),
        batch_size: Integer(env.fetch("BATCH_SIZE", "50"), 10),
        reader_iterations: Integer(env.fetch("READER_ITERS", "10000"), 10),
        instantiation_iterations: Integer(env.fetch("INSTANTIATION_ITERS", "1000"), 10),
        point_iterations: Integer(env.fetch("POINT_ITERS", "100"), 10),
        chain_iterations: Integer(env.fetch("CHAIN_ITERS", "1000"), 10),
        write_iterations: Integer(env.fetch("WRITE_ITERS", "50"), 10),
        bulk_insert_rows: Integer(env.fetch("BULK_ROWS", "100"), 10),
        skip_ar: env["SKIP_AR"] == "1",
        json: env["OUTPUT_JSON"] == "1"
      }

      parser = OptionParser.new do |opts|
        opts.banner = "Usage: ruby -Ilib -Ispec benchmarks/record_benchmark.rb [options]"
        opts.on("--database NAME", "PostgreSQL test database name") { |v| options[:database] = v }
        opts.on("--trials N", Integer, "Number of steady-state trials (default: 5)") { |v| options[:trials] = v }
        opts.on("--companies N", Integer, "Number of companies to seed (default: 10)") { |v| options[:companies] = v }
        opts.on("--users N", Integer, "Number of users to seed (default: 1000)") { |v| options[:users] = v }
        opts.on("--read-limit N", Integer, "Row count for primary warm read/pluck/batching (default: 200)") { |v| options[:read_limit] = v }
        opts.on("--large-read-limit N", Integer, "Row count for larger hydration workload (default: 1000)") { |v| options[:large_read_limit] = v }
        opts.on("--posts-per-user N", Integer, "Number of posts per user (default: 3)") { |v| options[:posts_per_user] = v }
        opts.on("--batch-size N", Integer, "Batch size for find_in_batches (default: 50)") { |v| options[:batch_size] = v }
        opts.on("--reader-iters N", Integer, "Iterations for hot attribute reader (default: 10000)") { |v| options[:reader_iterations] = v }
        opts.on("--instantiation-iters N", Integer, "Iterations for Model.new benchmark (default: 1000)") { |v| options[:instantiation_iterations] = v }
        opts.on("--point-iters N", Integer, "Iterations for find/first/take lookups (default: 100)") { |v| options[:point_iterations] = v }
        opts.on("--chain-iters N", Integer, "Iterations for lazy relation chaining (default: 1000)") { |v| options[:chain_iterations] = v }
        opts.on("--write-iters N", Integer, "Iterations for single-row writes & transactions (default: 50)") { |v| options[:write_iterations] = v }
        opts.on("--bulk-rows N", Integer, "Row count for bulk insert_all! (default: 100)") { |v| options[:bulk_insert_rows] = v }
        opts.on("--skip-ar", "Skip the isolated Active Record comparison subprocess") { options[:skip_ar] = true }
        opts.on("--json", "Emit JSON instead of formatted text") { options[:json] = true }
      end
      parser.parse!(argv.dup)

      validate_options!(options)
      options[:read_limit] = [options[:read_limit], options[:users]].min
      options[:large_read_limit] = [options[:large_read_limit], options[:users]].min
      options
    end

    def self.validate_options!(options)
      positive_keys = %i[
        trials
        companies
        users
        read_limit
        large_read_limit
        posts_per_user
        batch_size
        reader_iterations
        instantiation_iterations
        point_iterations
        chain_iterations
        write_iterations
        bulk_insert_rows
      ]
      positive_keys.each do |key|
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
      @read_limit = options.fetch(:read_limit)
      @large_read_limit = options.fetch(:large_read_limit)
      @posts_per_user = options.fetch(:posts_per_user)
      @batch_size = options.fetch(:batch_size)
      @reader_iterations = options.fetch(:reader_iterations)
      @instantiation_iterations = options.fetch(:instantiation_iterations)
      @point_iterations = options.fetch(:point_iterations)
      @chain_iterations = options.fetch(:chain_iterations)
      @write_iterations = options.fetch(:write_iterations)
      @bulk_insert_rows = options.fetch(:bulk_insert_rows)
      @skip_ar = options.fetch(:skip_ar)
      @preload_limits = build_preload_limits(@read_limit)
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
          read_limit: @read_limit,
          large_read_limit: @large_read_limit,
          posts_per_user: @posts_per_user,
          posts: @users * @posts_per_user,
          batch_size: @batch_size,
          preload_limits: @preload_limits,
          reader_iterations: @reader_iterations,
          instantiation_iterations: @instantiation_iterations,
          point_iterations: @point_iterations,
          chain_iterations: @chain_iterations,
          write_iterations: @write_iterations,
          bulk_insert_rows: @bulk_insert_rows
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

      conn.exec("ANALYZE companies, users, posts")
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
        Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, *yjit_flags, "-I#{File.join(ROOT, "lib")}", "-e", script)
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
          BenchUser.order(:id).limit(@read_limit).to_a
        end
        cold_preload = adapter.capture_queries(include_schema: true) do
          BenchUser.includes(:company, :posts).order(:id).limit(@preload_limits.first).to_a
        end

        raw_rows = cold_read.result.map(&:to_h)
        method_counts = measure_method_counts

        # Warm pluck, large read, and batching code paths before timed steady-state trials.
        BenchUser.order(:id).limit(@read_limit).pluck(:id, :email)
        BenchUser.order(:id).limit(@large_read_limit).to_a
        BenchUser.where(id: 1..@read_limit).limit(@read_limit).find_in_batches(batch_size: @batch_size) {}
        BenchUser.where(id: 1..@read_limit).find_in_batches(batch_size: @batch_size) {}
        raw_rows.map { |row| DataUser.new(**row) }

        data_baseline = measure_data_construction(raw_rows)
        warm_read = measure_vr_trials(adapter) { BenchUser.order(:id).limit(@read_limit).to_a }
        warm_pluck = measure_vr_trials(adapter) { BenchUser.order(:id).limit(@read_limit).pluck(:id, :email) }
        large_read = measure_vr_trials(adapter) { BenchUser.order(:id).limit(@large_read_limit).to_a }

        warm_read_memory = measure_retained_memory { BenchUser.order(:id).limit(@read_limit).to_a }
        warm_pluck_memory = measure_retained_memory { BenchUser.order(:id).limit(@read_limit).pluck(:id, :email) }
        large_read_memory = measure_retained_memory { BenchUser.order(:id).limit(@large_read_limit).to_a }

        sample_vr = cold_read.result.first
        sample_data = DataUser.new(**sample_vr.to_h)

        hot_reader = {
          data: measure_hot_reader(sample_data, @reader_iterations),
          value_record: measure_hot_reader(sample_vr, @reader_iterations, adapter: adapter)
        }

        instantiation = {
          data: measure_data_instantiation(@instantiation_iterations),
          value_record: measure_vr_instantiation(adapter, @instantiation_iterations)
        }

        point_and_chain = measure_vr_point_and_chain(adapter)
        writes = measure_vr_writes(adapter)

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
          large_read: large_read.merge(memory: large_read_memory),
          hot_reader: hot_reader,
          instantiation: instantiation,
          point_and_chain: point_and_chain,
          writes: writes,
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

    def measure_hot_reader(sample, iterations, adapter: nil)
      10.times do
        sample.id
        sample.first_name
      end
      app_queries = 0
      schema_queries = 0
      tx_queries = 0
      if adapter
        verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
          sample.id
          sample.first_name
        end
        app_queries = verified.application_events.size
        schema_queries = verified.schema_events.size
        tx_queries = verified.transaction_events.size
      end
      current_allocations

      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = current_allocations
        i = 0
        last_id = nil
        last_name = nil
        while i < iterations
          last_id = sample.id
          last_name = sample.first_name
          i += 1
        end
        alloc_after = current_allocations
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        raise "Unexpected attribute reader result" unless last_id && last_name

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: app_queries,
        schema_queries: schema_queries,
        transaction_queries: tx_queries
      )
    end

    def measure_data_instantiation(iterations)
      10.times do
        DataUser.new(
          id: nil,
          company_id: nil,
          first_name: "Sam",
          last_name: "Rivera",
          email: "sam@example.com",
          active: true,
          lock_version: nil,
          bio: nil,
          created_at: nil,
          updated_at: nil
        )
      end

      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        last_user = nil
        while i < iterations
          last_user = DataUser.new(
            id: nil,
            company_id: nil,
            first_name: "Sam",
            last_name: "Rivera",
            email: "sam@example.com",
            active: true,
            lock_version: nil,
            bio: nil,
            created_at: nil,
            updated_at: nil
          )
          i += 1
        end
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        raise "Unexpected DataUser instance" unless last_user.first_name == "Sam"

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: 0,
        schema_queries: 0,
        transaction_queries: 0
      )
    end

    def measure_vr_instantiation(adapter, iterations)
      10.times do
        BenchUser.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)
      end
      verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
        BenchUser.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)
      end

      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        last_user = nil
        while i < iterations
          last_user = BenchUser.new(
            first_name: "Sam",
            last_name: "Rivera",
            email: "sam@example.com",
            active: true
          )
          i += 1
        end
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        raise "Unexpected BenchUser instance" unless last_user.first_name == "Sam" && last_user.frozen?

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_point_and_chain(adapter)
      BenchUser.find(1)
      BenchUser.first
      BenchUser.take
      BenchUser.active.where.not(email: nil).order(:id).limit(10)

      {
        find: measure_vr_iterated_query_op(adapter, @point_iterations) { BenchUser.find(1) },
        first: measure_vr_iterated_query_op(adapter, @point_iterations) { BenchUser.first },
        take: measure_vr_iterated_query_op(adapter, @point_iterations) { BenchUser.take },
        lazy_chain: measure_vr_iterated_query_op(adapter, @chain_iterations) do
          BenchUser.active.where.not(email: nil).order(:id).limit(10)
        end
      }
    end

    def measure_vr_iterated_query_op(adapter, iterations)
      verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
        i = 0
        while i < iterations
          yield
          i += 1
        end
      end

      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        last_result = nil
        while i < iterations
          last_result = yield
          i += 1
        end
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        raise "Unexpected nil result in point/chain benchmark" if last_result.nil?

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_writes(adapter)
      # Warm up all write paths inside a rolled-back transaction.
      with_vr_rolled_back_transaction(adapter) do
        warm = BenchUser.create!(
          company_id: 1,
          first_name: "Warm",
          last_name: "User",
          email: "vr-warm-create@example.test",
          active: true,
          bio: "Warmup"
        )
        warm = BenchUser.update!(warm.with(bio: "Warmup updated"))
        BenchUser.delete!(warm)
        BenchUser.insert_all!([
          {
            company_id: 1,
            first_name: "Warm",
            last_name: "Bulk",
            email: "vr-warm-bulk@example.test",
            active: true,
            bio: "Warmup"
          }
        ])
      end
      adapter.transaction { nil }

      create_metric = measure_vr_create_trials(adapter, @write_iterations)
      update_metric = measure_vr_update_trials(adapter, @write_iterations)
      delete_metric = measure_vr_delete_trials(adapter, @write_iterations)
      transaction_metric = measure_vr_transaction_trials(adapter, @write_iterations)
      insert_all_metric = measure_vr_insert_all_trials(adapter, @bulk_insert_rows)
      post_write_user_count = BenchUser.count

      {
        create: create_metric,
        update: update_metric,
        delete: delete_metric,
        transaction: transaction_metric,
        insert_all: insert_all_metric,
        post_write_user_count: post_write_user_count
      }
    end

    def measure_vr_create_trials(adapter, iterations)
      verified = nil
      with_vr_rolled_back_transaction(adapter) do
        payloads = build_write_payloads("vr-verify-create", iterations)
        verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
          payloads.each { |attrs| BenchUser.create!(attrs) }
        end
      end

      times_ms = []
      allocations = []

      @trials.times do
        with_vr_rolled_back_transaction(adapter) do
          payloads = build_write_payloads("vr-create", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            BenchUser.create!(payloads[i])
            i += 1
          end
          alloc_after = GC.stat(:total_allocated_objects)
          end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

          times_ms << ((end_ns - start_ns) / 1_000_000.0)
          allocations << (alloc_after - alloc_before)
        end
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_update_trials(adapter, iterations)
      updated_bios = Array.new(iterations) { |i| -"VR updated bio #{i}" }.freeze

      verified = nil
      with_vr_rolled_back_transaction(adapter) do
        rows = seed_vr_scratch_users("vr-verify-update", iterations)
        verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
          i = 0
          while i < iterations
            BenchUser.update!(rows[i].with(bio: updated_bios[i]))
            i += 1
          end
        end
      end

      times_ms = []
      allocations = []

      @trials.times do
        with_vr_rolled_back_transaction(adapter) do
          rows = seed_vr_scratch_users("vr-update", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            BenchUser.update!(rows[i].with(bio: updated_bios[i]))
            i += 1
          end
          alloc_after = GC.stat(:total_allocated_objects)
          end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

          times_ms << ((end_ns - start_ns) / 1_000_000.0)
          allocations << (alloc_after - alloc_before)
        end
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_delete_trials(adapter, iterations)
      verified = nil
      with_vr_rolled_back_transaction(adapter) do
        rows = seed_vr_scratch_users("vr-verify-delete", iterations)
        verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
          i = 0
          while i < iterations
            BenchUser.delete!(rows[i])
            i += 1
          end
        end
      end

      times_ms = []
      allocations = []

      @trials.times do
        with_vr_rolled_back_transaction(adapter) do
          rows = seed_vr_scratch_users("vr-delete", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            BenchUser.delete!(rows[i])
            i += 1
          end
          alloc_after = GC.stat(:total_allocated_objects)
          end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

          times_ms << ((end_ns - start_ns) / 1_000_000.0)
          allocations << (alloc_after - alloc_before)
        end
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_transaction_trials(adapter, iterations)
      verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
        i = 0
        while i < iterations
          adapter.transaction { nil }
          i += 1
        end
      end

      times_ms = []
      allocations = []

      @trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        while i < iterations
          adapter.transaction { nil }
          i += 1
        end
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size,
        transaction_queries: verified.transaction_events.size
      )
    end

    def measure_vr_insert_all_trials(adapter, bulk_insert_rows)
      verified = nil
      with_vr_rolled_back_transaction(adapter) do
        rows = build_write_payloads("vr-verify-bulk", bulk_insert_rows)
        verified = adapter.capture_queries(include_schema: true, include_transactions: true) do
          BenchUser.insert_all!(rows)
        end
        raise "Unexpected VR insert_all! row count" unless verified.result.count == bulk_insert_rows
      end

      times_ms = []
      allocations = []

      @trials.times do
        with_vr_rolled_back_transaction(adapter) do
          rows = build_write_payloads("vr-bulk", bulk_insert_rows)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          result = BenchUser.insert_all!(rows)
          alloc_after = GC.stat(:total_allocated_objects)
          end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

          raise "Unexpected VR insert_all! row count" unless result.count == bulk_insert_rows

          times_ms << ((end_ns - start_ns) / 1_000_000.0)
          allocations << (alloc_after - alloc_before)
        end
      end

      summarize_metric(
        row_count: bulk_insert_rows,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified.application_events.size,
        schema_queries: verified.schema_events.size
      ).merge(transaction_queries: verified.transaction_events.size)
    end

    def with_vr_rolled_back_transaction(adapter)
      adapter.transaction do
        yield
        raise ValueRecord::Rollback
      end
    end

    def build_write_payloads(prefix, count)
      Array.new(count) do |i|
        {
          company_id: 1,
          first_name: "Bench",
          last_name: "User",
          email: -"#{prefix}-#{i}@example.test",
          active: true,
          bio: "Benchmark write payload"
        }
      end
    end

    def seed_vr_scratch_users(prefix, count)
      build_write_payloads(prefix, count).map { |attrs| BenchUser.create!(attrs) }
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
          base = BenchUser.where(id: 1..@read_limit)
          relation = bounded ? base.limit(@read_limit) : base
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
      base = BenchUser.where(id: 1..@read_limit)
      relation = bounded ? base.limit(@read_limit) : base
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
        read_limit: @read_limit,
        large_read_limit: @large_read_limit,
        batch_size: @batch_size,
        preload_limits: @preload_limits,
        reader_iterations: @reader_iterations,
        instantiation_iterations: @instantiation_iterations,
        point_iterations: @point_iterations,
        chain_iterations: @chain_iterations,
        write_iterations: @write_iterations,
        bulk_insert_rows: @bulk_insert_rows
      )
      env = {"BUNDLE_GEMFILE" => gemfile, "RUBYOPT" => ""}
      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(env, RbConfig.ruby, *yjit_flags, "-I#{File.join(ROOT, "spec")}", "-I#{ROOT}", worker, payload)
      end
      raise "Active Record benchmark worker failed: #{stderr}" unless status.success?

      JSON.parse(stdout)
    end

    def yjit_flags
      (defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?) ? ["--yjit"] : []
    end

    def evaluate_invariants(vr_metrics, ar_metrics)
      vr_methods = vr_metrics[:method_counts][:value_record]
      preload_app_counts = vr_metrics[:preloading].values.map { |entry| entry[:application_queries] }
      preload_schema_counts = vr_metrics[:preloading].values.map { |entry| entry[:schema_queries] }
      expected_bounded_queries = (@read_limit.to_f / @batch_size).ceil

      vr_point = vr_metrics[:point_and_chain]
      vr_writes = vr_metrics[:writes]

      vr_point_ok = %i[find first take].all? do |key|
        vr_point[key][:application_queries] == @point_iterations &&
          vr_point[key][:schema_queries].zero?
      end
      vr_lazy_ok = vr_point[:lazy_chain][:application_queries].zero? &&
        vr_point[:lazy_chain][:schema_queries].zero?
      vr_writes_ok = %i[create update delete].all? do |key|
        vr_writes[key][:application_queries] == @write_iterations &&
          vr_writes[key][:schema_queries].zero?
      end && vr_writes[:insert_all][:application_queries] == 1 &&
        vr_writes[:insert_all][:schema_queries].zero?

      invariants = {
        zero_forbidden_instance_methods: vr_methods[:forbidden_methods_present].empty?,
        zero_warm_read_schema_queries: vr_metrics[:warm_read][:schema_queries].zero? &&
          vr_metrics[:warm_pluck][:schema_queries].zero? &&
          vr_metrics[:large_read][:schema_queries].zero?,
        zero_warm_batch_schema_queries: vr_metrics[:batching][:bounded][:schema_queries].zero? &&
          vr_metrics[:batching][:unbounded][:schema_queries].zero?,
        constant_preload_queries: preload_app_counts.uniq == [3] && preload_schema_counts.all?(&:zero?),
        bounded_batch_query_count: vr_metrics[:batching][:bounded][:application_queries] == expected_bounded_queries,
        bounded_batch_peak_live_records: vr_metrics[:batching][:bounded][:peak_live_records] <= (@batch_size + 5),
        with_chain_structural_sharing: vr_metrics[:with_chains][:chain_10][:value_record][:shared_unchanged_attributes] &&
          vr_metrics[:with_chains][:chain_100][:value_record][:shared_unchanged_attributes] &&
          vr_metrics[:with_chains][:chain_10][:value_record][:baseline_preserved] &&
          vr_metrics[:with_chains][:chain_100][:value_record][:baseline_preserved],
        zero_sql_hot_attribute_reader: vr_metrics[:hot_reader][:value_record][:application_queries].zero? &&
          vr_metrics[:hot_reader][:value_record][:schema_queries].zero? &&
          vr_metrics[:hot_reader][:data][:allocations][:max].zero?,
        zero_sql_lazy_relation_chaining: vr_lazy_ok,
        single_query_point_lookups: vr_point_ok,
        single_query_writes_and_bulk_insert: vr_writes_ok,
        writes_preserve_fixture_count: vr_writes[:post_write_user_count] == @users
      }

      if ar_metrics
        ar_preload_counts = ar_metrics.fetch("preloading").values.map { |entry| entry.fetch("application_queries") }
        ar_point = ar_metrics.fetch("point_and_chain")
        ar_writes = ar_metrics.fetch("writes")

        invariants[:zero_sql_hot_attribute_reader] &&= ar_metrics.fetch("hot_reader").fetch("application_queries").zero? &&
          ar_metrics.fetch("hot_reader").fetch("schema_queries").zero?
        invariants[:ar_constant_preload_queries] = ar_preload_counts.uniq == [3]
        invariants[:zero_sql_lazy_relation_chaining] &&= ar_point.fetch("lazy_chain").fetch("application_queries").zero? &&
          ar_point.fetch("lazy_chain").fetch("schema_queries").zero?
        invariants[:single_query_point_lookups] &&= %w[find first take].all? do |key|
          ar_point.fetch(key).fetch("application_queries") == @point_iterations &&
            ar_point.fetch(key).fetch("schema_queries").zero?
        end
        invariants[:single_query_writes_and_bulk_insert] &&= %w[create update destroy delete].all? do |key|
          ar_writes.fetch(key).fetch("application_queries") == @write_iterations &&
            ar_writes.fetch(key).fetch("schema_queries").zero?
        end && ar_writes.fetch("insert_all").fetch("application_queries") == 1 &&
          ar_writes.fetch("insert_all").fetch("schema_queries").zero?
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

    def summarize_op_metric(iterations:, times_ms:, allocations:, application_queries:, schema_queries:, transaction_queries:)
      sorted_times = times_ms.sort
      sorted_allocs = allocations.sort
      median_ms = median(sorted_times)
      median_alloc = median(sorted_allocs)
      {
        iterations: iterations,
        application_queries: application_queries,
        schema_queries: schema_queries,
        transaction_queries: transaction_queries,
        latency_ms: {
          min: sorted_times.first.round(3),
          median: median_ms.round(3),
          max: sorted_times.last.round(3)
        },
        us_per_op_median: iterations.positive? ? ((median_ms * 1000.0) / iterations).round(2) : 0.0,
        ops_per_sec_median: median_ms.positive? ? ((iterations / median_ms) * 1000.0).round(1) : 0.0,
        allocations: {
          min: sorted_allocs.first,
          median: median_alloc.round(1),
          max: sorted_allocs.last,
          per_op_median: iterations.positive? ? (median_alloc.to_f / iterations).round(2) : 0.0
        }
      }
    end

    def current_allocations
      GC.stat(:total_allocated_objects)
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
      lines << "Fixture: #{fix[:companies]} companies, #{fix[:users]} users, #{fix[:posts]} posts (#{fix[:posts_per_user]}/user), read_limit=#{fix[:read_limit]}, large_read_limit=#{fix[:large_read_limit]}, batch_size=#{fix[:batch_size]}, trials=#{env[:trials]}"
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

      lines << "3. Warm Reads, Pluck & ::Data Baseline (N=#{fix[:read_limit]} users)"
      lines << format_table(
        ["Workload", "Queries (app/sch)", "Latency ms (min/med/max)", "Rows/s", "Allocs/row", "Retained B/row", "Shallow B"],
        read_rows(vr, ar)
      )
      lines << ""

      lines << "4. Larger Hydration Scale (User.order(:id).limit(#{fix[:large_read_limit]}).to_a)"
      lines << format_table(
        ["Workload", "Queries (app/sch)", "Latency ms (min/med/max)", "Rows/s", "Allocs/row", "Retained B/row", "Shallow B"],
        large_read_rows(vr, ar)
      )
      lines << ""

      lines << "5. Hot Attribute Reader (record.id + record.first_name, N=#{fix[:reader_iterations]} ops)"
      lines << format_table(
        ["Engine", "Latency ms (min/med/max)", "us/op", "Ops/s", "Allocs/op"],
        hot_reader_rows(vr, ar)
      )
      lines << ""

      lines << "6. In-Memory Instantiation (Model.new, N=#{fix[:instantiation_iterations]} ops)"
      lines << format_table(
        ["Engine", "Queries (app/sch)", "Latency ms (min/med/max)", "us/op", "Ops/s", "Allocs/obj"],
        instantiation_rows(vr, ar)
      )
      lines << ""

      lines << "7. Single-Row Point Lookups (N=#{fix[:point_iterations]}) & Lazy Relation Chaining (N=#{fix[:chain_iterations]})"
      lines << format_table(
        ["Workload", "Queries (app/sch)", "Latency ms (min/med/max)", "us/op", "Ops/s", "Allocs/op"],
        point_and_chain_rows(vr, ar)
      )
      lines << ""

      lines << "8. Writes & Transactions (N=#{fix[:write_iterations]} ops; bulk insert_all! N=#{fix[:bulk_insert_rows]} rows)"
      lines << format_table(
        ["Workload", "Queries (app/sch/tx)", "Latency ms (min/med/max)", "Ops/s or Rows/s", "Allocs/op or /row"],
        write_rows(vr, ar)
      )
      lines << ""

      lines << "9. Repeated #with Chains (::Data vs ValueRecord::Record)"
      lines << format_table(
        ["Workload", "Latency ms (min/med/max)", "Allocs (med)", "Allocs/with", "Retained B", "B/snapshot", "Shared attrs"],
        with_chain_rows(vr)
      )
      lines << ""

      lines << "10. Keyset Batching (find_in_batches, N=#{fix[:read_limit]}, batch_size=#{fix[:batch_size]})"
      lines << format_table(
        ["Workload", "Batches", "Queries (app/sch)", "Latency ms (min/med/max)", "Allocs/row", "Peak live"],
        batch_rows(vr, ar)
      )
      lines << ""

      lines << "11. Explicit Preloading (includes(:company, :posts) below batch limit)"
      lines << format_table(
        ["Workload", "Users/Posts", "Queries (app/sch)", "Latency ms (min/med/max)", "Allocs/user", "Retained B/user"],
        preload_rows(vr, ar, fix[:preload_limits])
      )
      lines << ""

      lines << "12. Invariants"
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

    def large_read_rows(vr, ar)
      rows = [read_row("ValueRecord large read", vr[:large_read])]
      rows << read_row_json("ActiveRecord large read", ar.fetch("large_read")) if ar
      rows
    end

    def hot_reader_rows(vr, ar)
      rows = [
        op_row_no_queries("::Data", vr[:hot_reader][:data]),
        op_row_no_queries("ValueRecord::Record", vr[:hot_reader][:value_record])
      ]
      rows << op_row_no_queries_json("ActiveRecord #{ar.fetch("version")}", ar.fetch("hot_reader")) if ar
      rows
    end

    def instantiation_rows(vr, ar)
      rows = [
        op_row("::Data.new", vr[:instantiation][:data]),
        op_row("ValueRecord.new", vr[:instantiation][:value_record])
      ]
      rows << op_row_json("ActiveRecord.new", ar.fetch("instantiation")) if ar
      rows
    end

    def point_and_chain_rows(vr, ar)
      vr_p = vr[:point_and_chain]
      ar_p = ar&.fetch("point_and_chain")
      pairs = [
        [:find, "find", "User.find(id)"],
        [:first, "first", "User.first"],
        [:take, "take", "User.take"],
        [:lazy_chain, "lazy_chain", "Lazy scope chain (0 SQL)"]
      ]
      pairs.flat_map do |sym, str, label|
        rows = [op_row("ValueRecord #{label}", vr_p[sym])]
        rows << op_row_json("ActiveRecord #{label}", ar_p.fetch(str)) if ar_p
        rows
      end
    end

    def write_rows(vr, ar)
      vr_w = vr[:writes]
      ar_w = ar&.fetch("writes")
      rows = [write_op_row("ValueRecord create!", vr_w[:create])]
      rows << write_op_row_json("ActiveRecord create!", ar_w.fetch("create")) if ar_w

      rows << write_op_row("ValueRecord update!", vr_w[:update])
      rows << write_op_row_json("ActiveRecord update!", ar_w.fetch("update")) if ar_w

      rows << write_op_row("ValueRecord delete!", vr_w[:delete])
      if ar_w
        rows << write_op_row_json("ActiveRecord destroy!", ar_w.fetch("destroy"))
        rows << write_op_row_json("ActiveRecord delete", ar_w.fetch("delete"))
      end

      rows << write_op_row("ValueRecord transaction { nil }", vr_w[:transaction])
      rows << write_op_row_json("ActiveRecord transaction { nil }", ar_w.fetch("transaction")) if ar_w

      rows << write_bulk_row("ValueRecord insert_all!", vr_w[:insert_all])
      rows << write_bulk_row_json("ActiveRecord insert_all!", ar_w.fetch("insert_all")) if ar_w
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

    def op_row_no_queries(label, m)
      lat = m[:latency_ms]
      [
        label,
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.2f", m[:us_per_op_median]),
        format("%.1f", m[:ops_per_sec_median]),
        format("%.2f", m[:allocations][:per_op_median])
      ]
    end

    def op_row_no_queries_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.2f", m.fetch("us_per_op_median")),
        format("%.1f", m.fetch("ops_per_sec_median")),
        format("%.2f", m.fetch("allocations").fetch("per_op_median"))
      ]
    end

    def op_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        "#{m[:application_queries]}/#{m[:schema_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.2f", m[:us_per_op_median]),
        format("%.1f", m[:ops_per_sec_median]),
        format("%.2f", m[:allocations][:per_op_median])
      ]
    end

    def op_row_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.2f", m.fetch("us_per_op_median")),
        format("%.1f", m.fetch("ops_per_sec_median")),
        format("%.2f", m.fetch("allocations").fetch("per_op_median"))
      ]
    end

    def write_op_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        "#{m[:application_queries]}/#{m[:schema_queries]}/#{m[:transaction_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:ops_per_sec_median]),
        format("%.2f", m[:allocations][:per_op_median])
      ]
    end

    def write_op_row_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}/#{m.fetch("transaction_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.1f", m.fetch("ops_per_sec_median")),
        format("%.2f", m.fetch("allocations").fetch("per_op_median"))
      ]
    end

    def write_bulk_row(label, m)
      lat = m[:latency_ms]
      [
        label,
        "#{m[:application_queries]}/#{m[:schema_queries]}/#{m[:transaction_queries]}",
        format_latency(lat[:min], lat[:median], lat[:max]),
        format("%.1f", m[:rows_per_sec_median]),
        format("%.1f", m[:allocations][:per_row_median])
      ]
    end

    def write_bulk_row_json(label, m)
      lat = m.fetch("latency_ms")
      [
        label,
        "#{m.fetch("application_queries")}/#{m.fetch("schema_queries")}/#{m.fetch("transaction_queries")}",
        format_latency(lat.fetch("min"), lat.fetch("median"), lat.fetch("max")),
        format("%.1f", m.fetch("rows_per_sec_median")),
        format("%.1f", m.fetch("allocations").fetch("per_row_median"))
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
