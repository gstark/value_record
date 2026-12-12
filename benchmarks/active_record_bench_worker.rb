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
  end

  class ActiveRecordPost < ActiveRecord::Base
    self.table_name = "posts"
    belongs_to :user, class_name: "ValueRecordBenchmarks::ActiveRecordUser", foreign_key: :user_id
  end

  module ActiveRecordWorker
    extend self

    def run(database:, trials:, batch_size:, preload_limits:)
      options = TestSupport::TestDatabase.with_connection(database) { |conn| conn.conninfo_hash.compact }
      ActiveRecord.default_timezone = :utc
      ActiveRecord::Base.establish_connection(options.merge(adapter: "postgresql", variables: {timezone: "UTC"}))

      cold_read = capture_sql { ActiveRecordUser.order(:id).to_a }
      cold_preload = capture_sql { ActiveRecordUser.includes(:company, :posts).order(:id).limit(preload_limits.first).to_a }

      # Ensure attribute methods are defined on ActiveRecordUser before measuring method counts.
      sample_user = cold_read[:result].first
      sample_user&.first_name

      method_counts = measure_method_counts
      max_user_id = ActiveRecordUser.maximum(:id)

      # Warm up pluck and batch paths so steady-state trials reflect warm caches.
      ActiveRecordUser.order(:id).pluck(:id, :email)
      ActiveRecordUser.find_in_batches(batch_size: batch_size) {}
      ActiveRecordUser.find_in_batches(batch_size: batch_size, finish: max_user_id) {}

      warm_read = measure_trials(trials) { capture_sql { ActiveRecordUser.order(:id).to_a } }
      warm_pluck = measure_trials(trials) { capture_sql { ActiveRecordUser.order(:id).pluck(:id, :email) } }

      warm_read_memory = measure_retained_memory { ActiveRecordUser.order(:id).to_a }
      warm_pluck_memory = measure_retained_memory { ActiveRecordUser.order(:id).pluck(:id, :email) }

      batch_bounded = measure_batch_trials(trials, batch_size: batch_size, finish: max_user_id)
      batch_unbounded = measure_batch_trials(trials, batch_size: batch_size, finish: nil)

      preloads = preload_limits.each_with_object({}) do |limit, map|
        # Warm this limit shape once before timing.
        ActiveRecordUser.includes(:company, :posts).order(:id).limit(limit).to_a
        map[limit.to_s] = measure_preload_trials(trials, limit: limit)
      end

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
        batching: {
          bounded: batch_bounded,
          unbounded: batch_unbounded
        },
        preloading: preloads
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
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
        payload = event.payload
        next if payload[:cached]

        if payload[:name] == "SCHEMA"
          schema_queries += 1
        else
          application_queries += 1
        end
      end
      result = yield
      {
        result: result,
        application_queries: application_queries,
        schema_queries: schema_queries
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

    def measure_batch_trials(trials, batch_size:, finish:)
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
          ActiveRecordUser.find_in_batches(batch_size: batch_size, finish: finish) do |batch|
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

      peak_live = measure_peak_live_records(batch_size: batch_size, finish: finish)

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

    def measure_peak_live_records(batch_size:, finish:)
      GC.start(full_mark: true, immediate_sweep: true)
      baseline_live = ObjectSpace.each_object(ActiveRecordUser).count
      peak_delta = 0
      ActiveRecordUser.find_in_batches(batch_size: batch_size, finish: finish) do |batch|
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

    def median(sorted)
      mid = sorted.length / 2
      if sorted.length.odd?
        sorted[mid]
      else
        (sorted[mid - 1] + sorted[mid]) / 2.0
      end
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
    batch_size: Integer(payload.fetch("batch_size")),
    preload_limits: payload.fetch("preload_limits").map { |n| Integer(n) }
  )
  puts JSON.generate(result)
rescue => error
  warn "#{error.class}: #{error.message}"
  abort "Active Record benchmark worker failed"
end
