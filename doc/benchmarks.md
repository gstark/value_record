# Record size, allocations, and query costs

This report measures `ValueRecord::Record` against pure Ruby `::Data` and an isolated `ActiveRecord` 8.1.4.1 subprocess across startup cost, method footprint, reads at 200 and 1,000 rows, scalar `pluck`, hot attribute access, in-memory instantiation, single-row lookups, lazy relation chaining, single-row and bulk writes, transactions, chained `#with` updates, keyset batching, and association preloading.

## Environment and reproduction

- **Ruby:** `ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM [x86_64-linux]`
- **PostgreSQL:** `17.12 (Ubuntu 17.12-1.pgdg24.04+1)`
- **OS and CPU:** Linux `6.12.115` (`x86_64`), AMD EPYC 9554P (16 vCPUs)
- **Libraries:** `ValueRecord 0.1.0` in the main process, `ActiveRecord 8.1.4.1` in an isolated subprocess loaded from `gemfiles/reference.gemfile`
- **Measurement tools:** Ruby standard library only (`Process.clock_gettime(Process::CLOCK_MONOTONIC)`, `GC.stat(:total_allocated_objects)`, `ObjectSpace.memsize_of`, and `ObjectSpace.memsize_of_all`). No external benchmark gems.

Run the full multi-trial suite against an isolated temporary PostgreSQL database that drops on exit:

```bash
TMPDB="value_record_test_bench"
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@4.0.10 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT
VALUE_RECORD_TEST_DB="$TMPDB" TRIALS=5 mise x ruby@4.0.10 -- bundle exec ruby -Ilib -Ispec benchmarks/record_benchmark.rb
```

Pass `--json` (or `OUTPUT_JSON=1`) for machine-readable output, or `SKIP_AR=1` (or `--skip-ar`) when `gemfiles/reference.gemfile` is not installed.

## Fixture sizes

The harness seeds a deterministic PostgreSQL dataset and runs `ANALYZE` before measuring:

- **Companies:** 10 rows
- **Users:** 1,000 rows (10 columns: `id`, `company_id`, `first_name`, `last_name`, `email`, `active`, `lock_version`, `bio`, `created_at`, `updated_at`)
- **Posts:** 3,000 rows (3 posts per user)
- **Primary read / pluck / batch slice:** `limit(200)` (`id` 1..200), `batch_size: 50`
- **Larger hydration read:** `limit(1000)` (all 1,000 users)
- **Preload page sizes:** `limit(10)`, `limit(50)`, and `limit(200)` (all below the 1,000-key preload batch limit)
- **Operation iteration counts:** 10,000 hot attribute reads, 1,000 `Model.new` instantiations, 100 each of `find`/`first`/`take`, 1,000 lazy relation chains, 50 each of single-row writes and empty transactions, and 100 rows per bulk `insert_all!`
- **Steady-state trials:** 5 timed and allocation-counted runs per workload after warming schema caches and code paths, reporting `min / median / max`

## Startup and cold costs

Initial `require` cost runs in a fresh Ruby process for each library. Cold query counts measure the first read (`User.order(:id).limit(200).to_a`) and first preload (`User.includes(:company, :posts).order(:id).limit(10).to_a`) before any table schema is cached.

| Engine | Require (ms) | Require allocations | Cold read (app / schema queries) | Cold preload (app / schema queries) |
| --- | ---: | ---: | :---: | :---: |
| `ValueRecord 0.1.0` | 65.710 | 40,879 | 1 / 1 | 3 / 2 |
| `ActiveRecord 8.1.4.1` | 79.424 | 36,268 | 1 / 12 | 3 / 4 |

`ValueRecord` runs 1 catalog query per table on first touch: 1 for `users` on the first read, then 2 more for `companies` and `posts` on the first preload (3 schema queries total across 3 tables, versus 16 for Active Record). Later queries on those tables run 0 schema queries.

## Public instance method comparison

All three classes represent the 10-column `users` table, with `belongs_to :company`, `has_many :posts`, and `scope :active` declared on both `ValueRecord::Record` and `ActiveRecord::Base`.

| Class | `public_instance_methods(false)` | `public_instance_methods - Object` | Total public instance methods | Forbidden persistence methods |
| --- | ---: | ---: | ---: | :---: |
| `::Data` (10 fields) | 10 | 15 | 68 | 0 |
| `ValueRecord::Record` | 0 | 22 | 75 | 0 |
| `ActiveRecord::Base` (8.1.4.1) | 6 | 522 | 592 | n/a |

`ValueRecord::Record` places generated column readers in an included `GeneratedReaders` module rather than on the subclass itself, so `BenchUser.public_instance_methods(false)` stays 0 and domain methods defined on a model subclass always win. (`ValueRecord::Record.public_instance_methods(false)` defines 18 methods.)

Compared to `::Data`, a `ValueRecord::Record` instance adds 7 non-Object public methods:

`association`, `association_loaded?`, `changed?`, `changes`, `loaded_associations`, `new_record?`, `persisted?`.

Declaring `belongs_to`, `has_many`, and `scope` adds zero instance methods because loaded associations are read via `association(:name)`. Checking `BenchUser` instances against persistence, callback, validation, and query method names (`save`, `save!`, `update`, `update!`, `destroy`, `destroy!`, `delete`, `reload`, `touch`, `toggle!`, `increment!`, `decrement!`, `valid?`, `invalid?`, `errors`, `before_save`, `after_save`, `where`, `find`, `pluck`, `connection`) returns 0 matches.

## Warm reads, scalar pluck, and `::Data` baseline

Measured over 200 user rows (`User.order(:id).limit(200)`) with warm schema caches across 5 trials. `::Data baseline` builds 200 `Data.define` instances in memory from the already-decoded attribute hashes of those same 200 rows.

| Workload (N=200) | Queries (app / schema) | Latency ms (min / median / max) | Median rows/s | Median allocs/row | Retained bytes/row | Shallow instance bytes |
| --- | :---: | :---: | ---: | ---: | ---: | ---: |
| `::Data` baseline (in-memory) | 0 / 0 | 0.077 / 0.085 / 0.092 | 2,357,211.9 | 2.0 | 168.7 | 160 |
| `ValueRecord` warm read | 1 / 0 | 0.780 / 0.803 / 1.245 | 248,923.4 | 8.3 | 1,030.4 | 80 |
| `ValueRecord` `pluck(:id, :email)` | 1 / 0 | 0.572 / 0.595 / 0.614 | 336,286.5 | 8.4 | 176.4 | 40 |
| `ActiveRecord` warm read | 1 / 0 | 1.257 / 1.387 / 1.542 | 144,209.2 | 13.6 | 1,578.8 | 320 |
| `ActiveRecord` `pluck(:id, :email)` | 1 / 0 | 0.891 / 0.998 / 1.217 | 200,499.6 | 5.6 | 296.4 | 40 |

Single-pass `PG::Result` hydration with lazily constructed per-result `PG::TypeMapByOid` C decoders lets `ValueRecord` eagerly decode all 10 columns (including UTC `timestamptz`) and deeply freeze every snapshot while running 1.73x faster than `ActiveRecord` on 200-row reads (0.803 ms vs 1.387 ms) with 39% fewer allocations (8.3 vs 13.6 allocs/row), 35% less retained memory (1,030.4 vs 1,578.8 B/row), and a 4x smaller shallow object (80 B vs 320 B). On scalar `pluck(:id, :email)`, `ValueRecord` runs 1.68x faster (0.595 ms vs 0.998 ms) and retains 40% less memory (176.4 vs 296.4 B/row).

## Larger hydration scale (`limit(1000)`)

Measured with `User.order(:id).limit(1000).to_a` across 5 trials on the 1,000-user table.

| Workload (N=1,000) | Queries (app / schema) | Latency ms (min / median / max) | Median rows/s | Median allocs/row | Retained bytes/row | Shallow instance bytes |
| --- | :---: | :---: | ---: | ---: | ---: | ---: |
| `ValueRecord` `limit(1000)` | 1 / 0 | 3.002 / 3.063 / 3.099 | 326,512.7 | 8.1 | 1,032.5 | 80 |
| `ActiveRecord` `limit(1000)` | 1 / 0 | 3.326 / 3.654 / 3.920 | 273,672.5 | 13.1 | 1,569.5 | 320 |

Scaling 5x from 200 to 1,000 rows keeps `ValueRecord` hydration linear (8.1 allocs/row, 1,032.5 B/row, 326,513 rows/s) and 1.19x faster than `ActiveRecord` (3.063 ms vs 3.654 ms) while eagerly decoding, validating, and deeply freezing all 10,000 field values with 38% fewer allocations and 34% less retained memory.

## Hot attribute reader

Measured over 10,000 iterations of `record.id` followed by `record.first_name` on an already-hydrated 10-column user instance (warmed before timing, 0 SQL).

| Engine (N=10,000 ops) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | ---: | ---: | ---: |
| `::Data` | 0.261 / 0.262 / 0.268 | 0.03 | 38,146,245.1 | 0.00 |
| `ValueRecord::Record` | 0.986 / 0.990 / 1.012 | 0.10 | 10,103,806.5 | 0.00 |
| `ActiveRecord 8.1.4.1` | 2.778 / 2.818 / 3.044 | 0.28 | 3,548,194.2 | 0.00 |

`ValueRecord::Record` reads attributes 2.85x faster than `ActiveRecord` (10.10M vs 3.55M ops/s) with 0.00 allocations per op because values are already decoded in a frozen hash and `GeneratedReaders` uses single-lookup `@attributes.fetch` without `return`-from-block overhead or `eval`.

## In-memory instantiation (`Model.new`)

Measured over 1,000 iterations of `Model.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)` (with `::Data.new` supplying `nil` for the remaining 6 columns of the 10-field type), 0 SQL.

| Engine (N=1,000 ops) | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/obj |
| --- | :---: | :---: | ---: | ---: | ---: |
| `::Data.new` | 0 / 0 | 0.516 / 0.528 / 0.544 | 0.53 | 1,893,968.1 | 2.00 |
| `ValueRecord.new` | 0 / 0 | 3.672 / 3.702 / 3.786 | 3.70 | 270,102.8 | 4.00 |
| `ActiveRecord.new` | 0 / 0 | 9.566 / 9.697 / 10.055 | 9.70 | 103,119.9 | 24.00 |

With precompiled schema casters, shared class-level `@schema_members`, and leaf fast paths in `TextCodec` and `ValueFreezer`, `ValueRecord.new` validates keys, casts every field through its codec, and produces a deeply frozen snapshot 2.62x faster than `ActiveRecord.new` (3.70 vs 9.70 us/op) with 6x fewer allocations (4.00 vs 24.00 allocs/obj).

## Single-row point lookups and lazy relation chaining

Point lookups (`User.find(1)`, `User.first`, `User.take`) run 100 iterations per trial (100 application queries, 0 schema queries). Lazy chaining builds `User.active.where.not(email: nil).order(:id).limit(10)` 1,000 times per trial without executing SQL.

| Workload | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | :---: | ---: | ---: | ---: |
| `ValueRecord` `User.find(id)` (100x) | 100 / 0 | 4.199 / 4.225 / 4.777 | 42.25 | 23,670.0 | 18.00 |
| `ActiveRecord` `User.find(id)` (100x) | 100 / 0 | 9.938 / 10.762 / 11.050 | 107.62 | 9,292.3 | 58.00 |
| `ValueRecord` `User.first` (100x) | 100 / 0 | 4.395 / 4.493 / 5.071 | 44.93 | 22,258.1 | 11.00 |
| `ActiveRecord` `User.first` (100x) | 100 / 0 | 17.551 / 17.665 / 20.160 | 176.65 | 5,660.8 | 128.00 |
| `ValueRecord` `User.take` (100x) | 100 / 0 | 3.910 / 4.041 / 4.090 | 40.41 | 24,746.1 | 11.00 |
| `ActiveRecord` `User.take` (100x) | 100 / 0 | 16.468 / 17.098 / 22.273 | 170.98 | 5,848.7 | 89.00 |
| `ValueRecord` lazy scope chain (1,000x) | 0 / 0 | 20.768 / 21.267 / 21.812 | 21.27 | 47,020.5 | 35.00 |
| `ActiveRecord` lazy scope chain (1,000x) | 0 / 0 | 27.492 / 28.513 / 28.695 | 28.51 | 35,071.6 | 76.00 |

`ValueRecord` beats `ActiveRecord` across all four workloads: 2.55x faster on `find(id)` (42.25 vs 107.62 us/op, 3.2x fewer allocations), 3.93x faster on `first` (44.93 vs 176.65 us/op), 4.23x faster on `take` (40.41 vs 170.98 us/op), and 1.34x faster on 0-SQL lazy scope chaining (21.27 vs 28.51 us/op, 35 vs 76 allocs/op) using compiler-generated canonical point-lookup templates, bounded per-connection prepared statements (configurable via `prepared_statements: false` for transaction poolers), cached frozen `nil` predicates, lock-free schema/predicate caches, and zero-hash `QueryState` spawning.

## Writes and transactions

Single-row writes (`create!`, `update!`, `delete!`, Active Record `destroy!` and `delete`) run 50 iterations per trial inside an already-materialized outer transaction that rolls back after each trial so fixture row counts stay identical across trials. Bulk `insert_all!` inserts 100 rows in a single SQL statement inside a rolled-back transaction. Empty `transaction { nil }` runs 50 standalone calls outside any outer transaction.

| Workload | Queries (app / schema / tx) | Latency ms (min / median / max) | Median ops/s or rows/s | Median allocs/op or /row |
| --- | :---: | :---: | ---: | ---: |
| `ValueRecord` `create!` (50x) | 50 / 0 / 0 | 4.043 / 4.149 / 4.477 | 12,050.1 ops/s | 69.00 /op |
| `ActiveRecord` `create!` (50x) | 50 / 0 / 0 | 16.090 / 17.615 / 23.542 | 2,838.5 ops/s | 168.04 /op |
| `ValueRecord` `update!` (50x) | 50 / 0 / 0 | 3.842 / 4.096 / 4.229 | 12,207.3 ops/s | 47.00 /op |
| `ActiveRecord` `update!` (50x) | 50 / 0 / 0 | 16.847 / 17.402 / 22.015 | 2,873.3 ops/s | 151.00 /op |
| `ValueRecord` `delete!` (50x) | 50 / 0 / 0 | 9.762 / 9.861 / 11.669 | 5,070.7 ops/s | 32.00 /op |
| `ActiveRecord` `destroy!` (50x) | 50 / 0 / 0 | 14.400 / 15.039 / 21.789 | 3,324.7 ops/s | 57.00 /op |
| `ActiveRecord` `delete` (50x) | 50 / 0 / 0 | 13.952 / 15.815 / 17.967 | 3,161.6 ops/s | 57.00 /op |
| `ValueRecord` `transaction { nil }` (50x) | 0 / 0 / 100 | 2.468 / 2.495 / 4.194 | 20,042.9 ops/s | 4.00 /op |
| `ActiveRecord` `transaction { nil }` (50x) | 0 / 0 / 0 | 0.309 / 0.357 / 0.375 | 139,871.9 ops/s | 10.00 /op |
| `ValueRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 1.926 / 1.933 / 2.031 | 51,722.8 rows/s | 31.7 /row |
| `ActiveRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 4.489 / 4.594 / 4.993 | 21,765.9 rows/s | 35.7 /row |

Key observations across writes and transactions:

- **Single-row `create!`, `update!`, and `delete!`:** With direct `WriteCompiler` PostgreSQL SQL compilation and shared `Quoter.default`, `ValueRecord` is 4.25x faster on `create!` (4.149 ms vs 17.615 ms, 2.4x fewer allocations), 4.25x faster on `update!` (4.096 ms vs 17.402 ms, 3.2x fewer allocations), and 1.52x–1.60x faster on `delete!` (9.861 ms vs Active Record's 15.039 ms `destroy!` and 15.815 ms `delete`, 1.8x fewer allocations) while returning a deeply frozen `RETURNING *` snapshot from PostgreSQL on every write. (Active Record also automatically includes `lock_version` checks on `users` because a `lock_version` column exists, whereas `ValueRecord` makes optimistic locking opt-in.)
- **Bulk `insert_all!` (100 rows):** Both execute 1 SQL statement (`RETURNING "id"`), and `ValueRecord` is 2.38x faster (1.933 ms vs 4.594 ms, 51,723 vs 21,766 rows/s) with fewer allocations per row (31.7 vs 35.7).
- **Empty `transaction { nil }`:** Active Record 8.1 defers `BEGIN` lazily until the first SQL statement inside the block, so 50 empty blocks execute 0 SQL statements (0.357 ms). `ValueRecord` intentionally opens and commits each PostgreSQL transaction eagerly (`BEGIN` + `COMMIT`, 100 SQL statements in 2.495 ms, or 49.9 us per real database transaction round-trip) so snapshot timing and transaction instrumentation stay explicit and predictable.

## Repeated `#with` chains

Measured by chaining 10 and 100 `record = record.with(first_name: ...)` calls starting from a hydrated 10-column `User` snapshot and retaining every intermediate snapshot in an array.

| Workload | Latency ms (min / median / max) | Median total allocs | Allocs per `#with` | Retained bytes (all snapshots) | Retained bytes per snapshot | Unchanged attributes shared |
| --- | :---: | ---: | ---: | ---: | ---: | :---: |
| `::Data` 10x `#with` | 0.013 / 0.016 / 0.021 | 41.0 | 4.1 | 1,760 | 176.0 | true |
| `ValueRecord` 10x `#with` | 0.051 / 0.056 / 0.068 | 61.0 | 6.1 | 7,520 | 752.0 | true |
| `::Data` 100x `#with` | 0.076 / 0.079 / 0.082 | 401.0 | 4.0 | 16,840 | 168.4 | true |
| `ValueRecord` 100x `#with` | 0.320 / 0.325 / 0.334 | 601.0 | 6.0 | 75,160 | 751.6 | true |

Scaling from 10 to 100 chained `#with` calls grows memory and allocations strictly linearly: `ValueRecord` uses 6.1 allocations per `#with` at 10 steps and 6.0 at 100 steps, and retains 752.0 B/snapshot at 10 steps vs 751.6 B/snapshot at 100 steps (a 10.0x total memory ratio for 10x snapshots). Unchanged deeply frozen attributes (`bio`, `email`, `last_name`, `created_at`, `updated_at`), `@members`, and the persisted baseline value in `changes[:first_name].first` keep identical `object_id` references across the chain.

## Keyset batching

Measured over the first 200 users (`id: 1..200`) with `batch_size: 50`. Bounded `ValueRecord` uses `User.where(id: 1..200).limit(200).find_in_batches(batch_size: 50)`; bounded `ActiveRecord` uses `User.where(id: 1..200).find_in_batches(batch_size: 50, finish: 200)`. Unbounded calls omit the upper bound. Peak live records are counted via `ObjectSpace.each_object` after `GC.start` inside each batch callback, relative to the pre-scan baseline.

| Workload (N=200, `batch_size: 50`) | Batches yielded | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/row | Peak live user records |
| --- | ---: | :---: | :---: | ---: | ---: |
| `ValueRecord` bounded (`limit(200)`) | 4 | 4 / 0 | 1.280 / 1.358 / 1.772 | 9.7 | 50 |
| `ValueRecord` unbounded | 4 | 5 / 0 | 1.330 / 1.354 / 1.467 | 10.0 | 50 |
| `ActiveRecord` bounded (`finish: 200`) | 4 | 5 / 0 | 2.864 / 3.075 / 3.491 | 17.6 | 100 |
| `ActiveRecord` unbounded | 4 | 5 / 0 | 2.851 / 2.928 / 3.352 | 17.5 | 100 |

When the total row count (200) is an exact multiple of `batch_size` (50), an unbounded keyset scan cannot know the fourth batch was the last without issuing one trailing cursor check, giving 5 queries. With an explicit `limit(200)`, `ValueRecord` stops after the fourth batch in 4 queries (0 schema queries), running 2.26x faster than `ActiveRecord` (1.358 ms vs 3.075 ms) with 45% fewer allocations per row (9.7 vs 17.6) and half the peak live user records (50 vs 100).

## Explicit preloading across page sizes

Measured with `User.includes(:company, :posts).order(:id).limit(n).to_a` at `n = 10`, `50`, and `200`, touching both preloaded associations on every returned user to confirm zero lazy queries.

| Workload | Users / Posts | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/user | Retained bytes/user |
| --- | :---: | :---: | :---: | ---: | ---: |
| `ValueRecord` `limit(10)` | 10 / 30 | 3 / 0 | 1.107 / 1.122 / 1.323 | 76.1 | 4,386.4 |
| `ActiveRecord` `limit(10)` | 10 / 30 | 3 / 0 | 2.633 / 2.673 / 3.156 | 153.6 | 8,389.6 |
| `ValueRecord` `limit(50)` | 50 / 150 | 3 / 0 | 1.785 / 1.873 / 1.915 | 44.8 | 4,037.6 |
| `ActiveRecord` `limit(50)` | 50 / 150 | 3 / 0 | 3.778 / 3.912 / 4.334 | 93.9 | 7,041.1 |
| `ValueRecord` `limit(200)` | 200 / 600 | 3 / 0 | 4.431 / 4.527 / 4.662 | 39.0 | 3,963.7 |
| `ActiveRecord` `limit(200)` | 200 / 600 | 3 / 0 | 9.159 / 9.712 / 9.884 | 82.7 | 6,788.5 |

Query count stays fixed at 3 application queries (1 for `users`, 1 for `companies`, 1 for `posts`) and 0 schema queries across all three page sizes. Even with variable-length `IN` queries marked non-preparable (matching Active Record to avoid server-side prepared-statement churn), `ValueRecord` runs 2.09x–2.38x faster than `ActiveRecord` across all three page sizes (4.527 ms vs 9.712 ms at `limit(200)`), allocates 2.1x fewer objects per user (39.0 vs 82.7), and retains 42% less memory per preloaded user graph (3,963.7 vs 6,788.5 B/user) by attaching frozen targets directly instead of per-record association proxies.

## Verified invariants

Every run of `benchmarks/record_benchmark.rb` checks all 13 invariants and exits non-zero if any fail:

- **Zero accidental persistence methods:** `ValueRecord::Record` instances expose 22 non-Object public methods (+7 over `::Data`) and 0 persistence, callback, validation, or query methods.
- **Zero per-row schema queries:** Warm 200-row reads, warm 1,000-row reads, warm `pluck`, warm keyset batches, and warm preloads execute 0 schema queries regardless of row count.
- **Zero SQL on hot attribute reads and lazy chaining:** Reading `record.id` and `record.first_name` executes 0 SQL with 0 allocations on both `::Data` and `ValueRecord::Record`, and chaining `User.active.where.not(email: nil).order(:id).limit(10)` executes 0 SQL on both engines.
- **Exact query counts on point lookups and writes:** `find(id)`, `first`, `take`, `create!`, `update!`, and `delete!` (plus Active Record `destroy!` and `delete`) each execute 1 application query per operation with 0 schema queries, and bulk `insert_all!` executes 1 application query for 100 rows.
- **Deterministic fixture preservation:** Write benchmarks run inside rolled-back transactions and verify the seeded `users` row count is unchanged afterward.
- **Constant preload query count below batch limit:** `User.includes(:company, :posts).order(:id).limit(n).to_a` executes 3 application queries at `limit(10)`, `limit(50)`, and `limit(200)` on both engines.
- **Linear `#with` chains with structural sharing:** 10x and 100x `#with` chains preserve object identity for unchanged attributes and baseline values with constant per-step allocations and retained bytes.
- **Bounded keyset batching:** Bounded `find_in_batches(batch_size: 50)` executes 4 queries across 200 users and keeps peak live user instances bounded to 50.
- **Dependency isolation:** The main `ValueRecord` benchmark process loads no `rails`, `activerecord`, `activemodel`, `activesupport`, or `sequel` files or gems.
