# frozen_string_literal: true

require "bundler"

# Resolve the separate reference Gemfile without creating a lockfile.
Bundler::Definition.no_lock = true
Bundler.ui.silence { Bundler.setup }

require "json"
require "objspace"

STARTUP_START_NS = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
STARTUP_ALLOC_BEFORE = GC.stat(:total_allocated_objects)
require "active_record"
STARTUP_ALLOC_AFTER = GC.stat(:total_allocated_objects)
STARTUP_END_NS = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

require "support/test_database"

EXPECTED_ACTIVE_RECORD_VERSION = "8.1.4.1"
unless ActiveRecord.version.to_s == EXPECTED_ACTIVE_RECORD_VERSION
  abort "Unexpected Active Record version: #{ActiveRecord.version} (expected #{EXPECTED_ACTIVE_RECORD_VERSION})"
end

module ValueRecordBenchmarks
  class ActiveRecordCompany < ActiveRecord::Base
    self.table_name = "companies"
    has_many :users, class_name: "ValueRecordBenchmarks::ActiveRecordUser", foreign_key: :company_id
  end

  class ActiveRecordUser < ActiveRecord::Base
    self.table_name = "users"
    belongs_to :company, class_name: "ValueRecordBenchmarks::ActiveRecordCompany", foreign_key: :company_id
    has_many :posts, class_name: "ValueRecordBenchmarks::ActiveRecordPost", foreign_key: :user_id

    scope :active, -> { where(active: true) }
  end

  class ActiveRecordPost < ActiveRecord::Base
    self.table_name = "posts"
    belongs_to :user, class_name: "ValueRecordBenchmarks::ActiveRecordUser", foreign_key: :user_id
  end

  module ActiveRecordWorker
    extend self

    def run(
      database:,
      trials:,
      read_limit:,
      large_read_limit:,
      batch_size:,
      preload_limits:,
      reader_iterations:,
      instantiation_iterations:,
      point_iterations:,
      chain_iterations:,
      write_iterations:,
      bulk_insert_rows:
    )
      options = TestSupport::TestDatabase.with_connection(database) { |conn| conn.conninfo_hash.compact }
      ActiveRecord.default_timezone = :utc
      ActiveRecord::Base.establish_connection(options.merge(adapter: "postgresql", variables: {timezone: "UTC"}))

      cold_read = capture_sql { ActiveRecordUser.order(:id).limit(read_limit).to_a }
      cold_preload = capture_sql { ActiveRecordUser.includes(:company, :posts).order(:id).limit(preload_limits.first).to_a }

      # Ensure attribute methods are defined on ActiveRecordUser before measuring method counts.
      sample_user = cold_read[:result].first
      sample_user&.id
      sample_user&.first_name

      method_counts = measure_method_counts

      # Warm up pluck, large read, and batch paths so steady-state trials reflect warm caches.
      ActiveRecordUser.order(:id).limit(read_limit).pluck(:id, :email)
      ActiveRecordUser.order(:id).limit(large_read_limit).to_a
      ActiveRecordUser.where(id: 1..read_limit).find_in_batches(batch_size: batch_size) {}
      ActiveRecordUser.where(id: 1..read_limit).find_in_batches(batch_size: batch_size, finish: read_limit) {}

      warm_read = measure_trials(trials) { capture_sql { ActiveRecordUser.order(:id).limit(read_limit).to_a } }
      warm_pluck = measure_trials(trials) { capture_sql { ActiveRecordUser.order(:id).limit(read_limit).pluck(:id, :email) } }
      large_read = measure_trials(trials) { capture_sql { ActiveRecordUser.order(:id).limit(large_read_limit).to_a } }

      warm_read_memory = measure_retained_memory { ActiveRecordUser.order(:id).limit(read_limit).to_a }
      warm_pluck_memory = measure_retained_memory { ActiveRecordUser.order(:id).limit(read_limit).pluck(:id, :email) }
      large_read_memory = measure_retained_memory { ActiveRecordUser.order(:id).limit(large_read_limit).to_a }

      batch_bounded = measure_batch_trials(trials, read_limit: read_limit, batch_size: batch_size, finish: read_limit)
      batch_unbounded = measure_batch_trials(trials, read_limit: read_limit, batch_size: batch_size, finish: nil)

      preloads = preload_limits.each_with_object({}) do |limit, map|
        # Warm this limit shape once before timing.
        ActiveRecordUser.includes(:company, :posts).order(:id).limit(limit).to_a
        map[limit.to_s] = measure_preload_trials(trials, limit: limit)
      end

      hot_reader = measure_hot_reader(trials, sample_user, reader_iterations)
      instantiation = measure_instantiation(trials, instantiation_iterations)
      point_and_chain = measure_point_and_chain(trials, point_iterations: point_iterations, chain_iterations: chain_iterations)
      writes = measure_writes(trials, write_iterations: write_iterations, bulk_insert_rows: bulk_insert_rows)

      {
        engine: "active_record",
        version: ActiveRecord.version.to_s,
        startup: {
          require_ms: round_ms(STARTUP_END_NS - STARTUP_START_NS),
          require_allocations: STARTUP_ALLOC_AFTER - STARTUP_ALLOC_BEFORE,
          cold_read_application_queries: cold_read[:application_queries],
          cold_read_schema_queries: cold_read[:schema_queries],
          cold_preload_application_queries: cold_preload[:application_queries],
          cold_preload_schema_queries: cold_preload[:schema_queries]
        },
        method_counts: method_counts,
        warm_read: warm_read.merge(memory: warm_read_memory),
        warm_pluck: warm_pluck.merge(memory: warm_pluck_memory),
        large_read: large_read.merge(memory: large_read_memory),
        batching: {
          bounded: batch_bounded,
          unbounded: batch_unbounded
        },
        preloading: preloads,
        hot_reader: hot_reader,
        instantiation: instantiation,
        point_and_chain: point_and_chain,
        writes: writes
      }
    ensure
      ActiveRecord::Base.connection_pool.disconnect! if ActiveRecord::Base.connected?
    end

    private

    def measure_method_counts
      obj_methods = Object.public_instance_methods
      own_methods = ActiveRecordUser.public_instance_methods(false)
      non_object = ActiveRecordUser.public_instance_methods - obj_methods
      {
        own_public_instance_methods: own_methods.size,
        non_object_public_instance_methods: non_object.size,
        total_public_instance_methods: ActiveRecordUser.public_instance_methods.size
      }
    end

    def capture_sql
      application_queries = 0
      schema_queries = 0
      transaction_queries = 0
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
        payload = event.payload
        next if payload[:cached]

        case payload[:name]
        when "SCHEMA"
          schema_queries += 1
        when "TRANSACTION"
          transaction_queries += 1
        else
          application_queries += 1
        end
      end
      result = yield
      {
        result: result,
        application_queries: application_queries,
        schema_queries: schema_queries,
        transaction_queries: transaction_queries
      }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    end

    def measure_trials(trials)
      times_ms = []
      allocations = []
      row_count = 0
      application_queries = nil
      schema_queries = nil

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = yield
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        result = captured[:result]
        row_count = result.size
        application_queries = captured[:application_queries]
        schema_queries = captured[:schema_queries]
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

    def measure_hot_reader(trials, sample_user, iterations)
      # Warm up readers and allocation counter so decoded attributes and call caches
      # are populated before timing.
      10.times do
        sample_user.id
        sample_user.first_name
      end
      verified = capture_sql do
        sample_user.id
        sample_user.first_name
      end
      current_allocations

      times_ms = []
      allocations = []

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = current_allocations
        i = 0
        last_id = nil
        last_name = nil
        while i < iterations
          last_id = sample_user.id
          last_name = sample_user.first_name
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_instantiation(trials, iterations)
      # Warm up model instantiation and verify zero SQL.
      10.times do
        ActiveRecordUser.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)
      end
      verified = capture_sql do
        ActiveRecordUser.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)
      end

      times_ms = []
      allocations = []

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        last_user = nil
        while i < iterations
          last_user = ActiveRecordUser.new(
            first_name: "Sam",
            last_name: "Rivera",
            email: "sam@example.com",
            active: true
          )
          i += 1
        end
        alloc_after = GC.stat(:total_allocated_objects)
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

        raise "Unexpected instantiated user" unless last_user.first_name == "Sam"

        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      summarize_op_metric(
        iterations: iterations,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_point_and_chain(trials, point_iterations:, chain_iterations:)
      # Warm up point lookup and relation chaining paths.
      ActiveRecordUser.find(1)
      ActiveRecordUser.first
      ActiveRecordUser.take
      ActiveRecordUser.active.where.not(email: nil).order(:id).limit(10)

      {
        find: measure_iterated_query_op(trials, point_iterations) { ActiveRecordUser.find(1) },
        first: measure_iterated_query_op(trials, point_iterations) { ActiveRecordUser.first },
        take: measure_iterated_query_op(trials, point_iterations) { ActiveRecordUser.take },
        lazy_chain: measure_iterated_query_op(trials, chain_iterations) do
          ActiveRecordUser.active.where.not(email: nil).order(:id).limit(10)
        end
      }
    end

    def measure_iterated_query_op(trials, iterations)
      verified = capture_sql do
        i = 0
        while i < iterations
          yield
          i += 1
        end
      end

      times_ms = []
      allocations = []

      trials.times do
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_writes(trials, write_iterations:, bulk_insert_rows:)
      # Warm up all write paths inside a rolled-back transaction so column
      # metadata and prepared statements are loaded before timed trials.
      with_rolled_back_transaction do
        warm = ActiveRecordUser.create!(
          company_id: 1,
          first_name: "Warm",
          last_name: "User",
          email: "ar-warm-create@example.test",
          active: true,
          bio: "Warmup"
        )
        warm.update!(bio: "Warmup updated")
        warm.destroy!

        warm_del = ActiveRecordUser.create!(
          company_id: 1,
          first_name: "Warm",
          last_name: "Delete",
          email: "ar-warm-delete@example.test",
          active: true,
          bio: "Warmup"
        )
        warm_del.delete

        ActiveRecordUser.insert_all!([
          {
            company_id: 1,
            first_name: "Warm",
            last_name: "Bulk",
            email: "ar-warm-bulk@example.test",
            active: true,
            bio: "Warmup"
          }
        ])
      end
      ActiveRecord::Base.transaction { nil }

      {
        create: measure_create_trials(trials, write_iterations),
        update: measure_update_trials(trials, write_iterations),
        destroy: measure_destroy_or_delete_trials(trials, write_iterations, method_name: :destroy!),
        delete: measure_destroy_or_delete_trials(trials, write_iterations, method_name: :delete),
        transaction: measure_transaction_trials(trials, write_iterations),
        insert_all: measure_insert_all_trials(trials, bulk_insert_rows)
      }
    end

    def measure_create_trials(trials, iterations)
      verified = nil
      with_rolled_back_transaction do
        payloads = build_write_payloads("ar-verify-create", iterations)
        verified = capture_sql do
          payloads.each { |attrs| ActiveRecordUser.create!(attrs) }
        end
      end

      times_ms = []
      allocations = []

      trials.times do
        with_rolled_back_transaction do
          payloads = build_write_payloads("ar-create", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            ActiveRecordUser.create!(payloads[i])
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_update_trials(trials, iterations)
      updated_bios = Array.new(iterations) { |i| -"AR updated bio #{i}" }.freeze

      verified = nil
      with_rolled_back_transaction do
        rows = seed_scratch_users("ar-verify-update", iterations)
        verified = capture_sql do
          i = 0
          while i < iterations
            rows[i].update!(bio: updated_bios[i])
            i += 1
          end
        end
      end

      times_ms = []
      allocations = []

      trials.times do
        with_rolled_back_transaction do
          rows = seed_scratch_users("ar-update", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            rows[i].update!(bio: updated_bios[i])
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_destroy_or_delete_trials(trials, iterations, method_name:)
      verified = nil
      with_rolled_back_transaction do
        rows = seed_scratch_users("ar-verify-#{method_name}", iterations)
        verified = capture_sql do
          i = 0
          while i < iterations
            rows[i].public_send(method_name)
            i += 1
          end
        end
      end

      times_ms = []
      allocations = []

      trials.times do
        with_rolled_back_transaction do
          rows = seed_scratch_users("ar-#{method_name}", iterations)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          i = 0
          while i < iterations
            rows[i].public_send(method_name)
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_transaction_trials(trials, iterations)
      verified = capture_sql do
        i = 0
        while i < iterations
          ActiveRecord::Base.transaction { nil }
          i += 1
        end
      end

      times_ms = []
      allocations = []

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_before = GC.stat(:total_allocated_objects)
        i = 0
        while i < iterations
          ActiveRecord::Base.transaction { nil }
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
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries],
        transaction_queries: verified[:transaction_queries]
      )
    end

    def measure_insert_all_trials(trials, bulk_insert_rows)
      verified = nil
      with_rolled_back_transaction do
        rows = build_write_payloads("ar-verify-bulk", bulk_insert_rows)
        verified = capture_sql { ActiveRecordUser.insert_all!(rows) }
        raise "Unexpected AR insert_all! row count" unless verified[:result].rows.size == bulk_insert_rows
      end

      times_ms = []
      allocations = []

      trials.times do
        with_rolled_back_transaction do
          rows = build_write_payloads("ar-bulk", bulk_insert_rows)
          GC.start(full_mark: true, immediate_sweep: true)
          start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
          alloc_before = GC.stat(:total_allocated_objects)
          result = ActiveRecordUser.insert_all!(rows)
          alloc_after = GC.stat(:total_allocated_objects)
          end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

          raise "Unexpected AR insert_all! row count" unless result.rows.size == bulk_insert_rows

          times_ms << ((end_ns - start_ns) / 1_000_000.0)
          allocations << (alloc_after - alloc_before)
        end
      end

      summarize_metric(
        row_count: bulk_insert_rows,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: verified[:application_queries],
        schema_queries: verified[:schema_queries]
      ).merge(transaction_queries: verified[:transaction_queries])
    end

    def with_rolled_back_transaction
      ActiveRecord::Base.transaction do
        # Materialize the outer transaction before timed statements so Active Record's
        # lazy BEGIN does not land inside the timed region.
        ActiveRecord::Base.connection.exec_query("SELECT 1")
        yield
        raise ActiveRecord::Rollback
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

    def seed_scratch_users(prefix, count)
      build_write_payloads(prefix, count).map { |attrs| ActiveRecordUser.create!(attrs) }
    end

    def measure_batch_trials(trials, read_limit:, batch_size:, finish:)
      times_ms = []
      allocations = []
      row_count = 0
      batch_count = 0
      application_queries = nil
      schema_queries = nil

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = capture_sql do
          batches = 0
          rows = 0
          ActiveRecordUser.where(id: 1..read_limit).find_in_batches(batch_size: batch_size, finish: finish) do |batch|
            batches += 1
            rows += batch.size
          end
          {batches: batches, rows: rows}
        end
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        batch_count = captured[:result][:batches]
        row_count = captured[:result][:rows]
        application_queries = captured[:application_queries]
        schema_queries = captured[:schema_queries]
        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      peak_live = measure_peak_live_records(read_limit: read_limit, batch_size: batch_size, finish: finish)

      summarize_metric(
        row_count: row_count,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: application_queries,
        schema_queries: schema_queries
      ).merge(
        batch_size: batch_size,
        batch_count: batch_count,
        peak_live_records: peak_live
      )
    end

    def measure_peak_live_records(read_limit:, batch_size:, finish:)
      GC.start(full_mark: true, immediate_sweep: true)
      baseline_live = ObjectSpace.each_object(ActiveRecordUser).count
      peak_delta = 0
      ActiveRecordUser.where(id: 1..read_limit).find_in_batches(batch_size: batch_size, finish: finish) do |batch|
        GC.start(full_mark: true, immediate_sweep: true)
        live_delta = [ObjectSpace.each_object(ActiveRecordUser).count - baseline_live, 0].max
        peak_delta = live_delta if live_delta > peak_delta
        # Keep batch referenced until after live count.
        batch.size
      end
      peak_delta
    end

    def measure_preload_trials(trials, limit:)
      times_ms = []
      allocations = []
      row_count = 0
      post_count = 0
      application_queries = nil
      schema_queries = nil

      trials.times do
        GC.start(full_mark: true, immediate_sweep: true)
        alloc_before = GC.stat(:total_allocated_objects)
        start_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        captured = capture_sql do
          users = ActiveRecordUser.includes(:company, :posts).order(:id).limit(limit).to_a
          # Touch preloaded associations to verify zero lazy queries.
          loaded_posts = users.sum { |user| user.posts.size }
          users.each(&:company)
          {users: users, loaded_posts: loaded_posts}
        end
        end_ns = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        alloc_after = GC.stat(:total_allocated_objects)

        row_count = captured[:result][:users].size
        post_count = captured[:result][:loaded_posts]
        application_queries = captured[:application_queries]
        schema_queries = captured[:schema_queries]
        times_ms << ((end_ns - start_ns) / 1_000_000.0)
        allocations << (alloc_after - alloc_before)
      end

      memory = measure_retained_memory { ActiveRecordUser.includes(:company, :posts).order(:id).limit(limit).to_a }

      summarize_metric(
        row_count: row_count,
        times_ms: times_ms,
        allocations: allocations,
        application_queries: application_queries,
        schema_queries: schema_queries
      ).merge(
        limit: limit,
        loaded_posts: post_count,
        memory: memory
      )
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

    def median(sorted)
      mid = sorted.length / 2
      if sorted.length.odd?
        sorted[mid]
      else
        (sorted[mid - 1] + sorted[mid]) / 2.0
      end
    end

    def current_allocations
      GC.stat(:total_allocated_objects)
    end

    def round_ms(nanoseconds)
      (nanoseconds / 1_000_000.0).round(3)
    end
  end
end

begin
  payload = JSON.parse(ARGV.fetch(0))
  result = ValueRecordBenchmarks::ActiveRecordWorker.run(
    database: payload.fetch("database"),
    trials: Integer(payload.fetch("trials")),
    read_limit: Integer(payload.fetch("read_limit")),
    large_read_limit: Integer(payload.fetch("large_read_limit")),
    batch_size: Integer(payload.fetch("batch_size")),
    preload_limits: payload.fetch("preload_limits").map { |n| Integer(n) },
    reader_iterations: Integer(payload.fetch("reader_iterations")),
    instantiation_iterations: Integer(payload.fetch("instantiation_iterations")),
    point_iterations: Integer(payload.fetch("point_iterations")),
    chain_iterations: Integer(payload.fetch("chain_iterations")),
    write_iterations: Integer(payload.fetch("write_iterations")),
    bulk_insert_rows: Integer(payload.fetch("bulk_insert_rows"))
  )
  puts JSON.generate(result)
rescue => error
  warn "#{error.class}: #{error.message}"
  abort "Active Record benchmark worker failed"
end
