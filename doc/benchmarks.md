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
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@3.4.13 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT
VALUE_RECORD_TEST_DB="$TMPDB" TRIALS=5 mise x ruby@3.4.13 -- bundle exec ruby -Ilib -Ispec benchmarks/record_benchmark.rb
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
| `ValueRecord 0.1.0` | 58.791 | 36,435 | 1 / 1 | 3 / 2 |
| `ActiveRecord 8.1.4.1` | 85.530 | 36,267 | 1 / 12 | 3 / 4 |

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
| `::Data` baseline (in-memory) | 0 / 0 | 0.098 / 0.104 / 0.129 | 1,921,691.1 | 2.0 | 168.7 | 160 |
| `ValueRecord` warm read | 1 / 0 | 0.861 / 0.891 / 1.135 | 224,529.6 | 8.4 | 1,030.4 | 80 |
| `ValueRecord` `pluck(:id, :email)` | 1 / 0 | 0.638 / 0.681 / 0.773 | 293,525.8 | 8.4 | 176.4 | 40 |
| `ActiveRecord` warm read | 1 / 0 | 1.063 / 1.157 / 1.181 | 172,925.9 | 13.6 | 1,578.8 | 320 |
| `ActiveRecord` `pluck(:id, :email)` | 1 / 0 | 0.727 / 0.768 / 0.904 | 260,457.7 | 5.6 | 296.4 | 40 |

Single-pass `PG::Result` hydration with lazily constructed per-result `PG::TypeMapByOid` C decoders lets `ValueRecord` eagerly decode all 10 columns (including UTC `timestamptz`) and deeply freeze every snapshot while running 1.30x faster than `ActiveRecord` on 200-row reads (0.891 ms vs 1.157 ms) with 38% fewer allocations (8.4 vs 13.6 allocs/row), 35% less retained memory (1,030.4 vs 1,578.8 B/row), and a 4x smaller shallow object (80 B vs 320 B). On scalar `pluck(:id, :email)`, `ValueRecord` stays faster (0.681 ms vs 0.768 ms) and retains 40% less memory (176.4 vs 296.4 B/row).

## Larger hydration scale (`limit(1000)`)

Measured with `User.order(:id).limit(1000).to_a` across 5 trials on the 1,000-user table.

| Workload (N=1,000) | Queries (app / schema) | Latency ms (min / median / max) | Median rows/s | Median allocs/row | Retained bytes/row | Shallow instance bytes |
| --- | :---: | :---: | ---: | ---: | ---: | ---: |
| `ValueRecord` `limit(1000)` | 1 / 0 | 3.302 / 3.461 / 3.498 | 288,922.0 | 8.1 | 1,032.5 | 80 |
| `ActiveRecord` `limit(1000)` | 1 / 0 | 3.148 / 3.296 / 3.949 | 303,438.8 | 13.1 | 1,569.5 | 320 |

Scaling 5x from 200 to 1,000 rows keeps `ValueRecord` hydration linear (8.1 allocs/row, 1,032.5 B/row, 288,922 rows/s) and within ~5% of `ActiveRecord`'s median latency (3.461 ms vs 3.296 ms) while eagerly decoding, validating, and deeply freezing all 10,000 field values with 38% fewer allocations and 34% less retained memory.

## Hot attribute reader

Measured over 10,000 iterations of `record.id` followed by `record.first_name` on an already-hydrated 10-column user instance (warmed before timing, 0 SQL).

| Engine (N=10,000 ops) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | ---: | ---: | ---: |
| `::Data` | 0.262 / 0.269 / 0.271 | 0.03 | 37,226,201.3 | 0.00 |
| `ValueRecord::Record` | 0.994 / 0.995 / 1.003 | 0.10 | 10,046,353.9 | 0.00 |
| `ActiveRecord 8.1.4.1` | 2.705 / 2.855 / 2.908 | 0.29 | 3,502,597.5 | 0.00 |

`ValueRecord::Record` reads attributes 2.87x faster than `ActiveRecord` (10.05M vs 3.50M ops/s) with 0.00 allocations per op because values are already decoded in a frozen hash and `GeneratedReaders` uses single-lookup `@attributes.fetch` without `return`-from-block overhead or `eval`.

## In-memory instantiation (`Model.new`)

Measured over 1,000 iterations of `Model.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)` (with `::Data.new` supplying `nil` for the remaining 6 columns of the 10-field type), 0 SQL.

| Engine (N=1,000 ops) | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/obj |
| --- | :---: | :---: | ---: | ---: | ---: |
| `::Data.new` | 0 / 0 | 0.542 / 0.562 / 0.576 | 0.56 | 1,778,176.1 | 2.00 |
| `ValueRecord.new` | 0 / 0 | 3.718 / 3.750 / 3.835 | 3.75 | 266,679.5 | 4.00 |
| `ActiveRecord.new` | 0 / 0 | 9.788 / 9.929 / 10.258 | 9.93 | 100,711.9 | 24.00 |

With precompiled schema casters, shared class-level `@schema_members`, and leaf fast paths in `TextCodec` and `ValueFreezer`, `ValueRecord.new` validates keys, casts every field through its codec, and produces a deeply frozen snapshot 2.65x faster than `ActiveRecord.new` (3.75 vs 9.93 us/op) with 6x fewer allocations (4.00 vs 24.00 allocs/obj).

## Single-row point lookups and lazy relation chaining

Point lookups (`User.find(1)`, `User.first`, `User.take`) run 100 iterations per trial (100 application queries, 0 schema queries). Lazy chaining builds `User.active.where.not(email: nil).order(:id).limit(10)` 1,000 times per trial without executing SQL.

| Workload | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | :---: | ---: | ---: | ---: |
| `ValueRecord` `User.find(id)` (100x) | 100 / 0 | 4.140 / 4.790 / 8.920 | 47.90 | 20,876.5 | 18.00 |
| `ActiveRecord` `User.find(id)` (100x) | 100 / 0 | 8.474 / 8.654 / 10.311 | 86.54 | 11,554.7 | 58.00 |
| `ValueRecord` `User.first` (100x) | 100 / 0 | 3.813 / 4.347 / 9.874 | 43.47 | 23,004.3 | 11.00 |
| `ActiveRecord` `User.first` (100x) | 100 / 0 | 17.179 / 18.539 / 26.115 | 185.39 | 5,393.9 | 128.00 |
| `ValueRecord` `User.take` (100x) | 100 / 0 | 3.707 / 3.786 / 4.351 | 37.86 | 26,409.7 | 11.00 |
| `ActiveRecord` `User.take` (100x) | 100 / 0 | 16.598 / 17.143 / 24.093 | 171.43 | 5,833.4 | 89.00 |
| `ValueRecord` lazy scope chain (1,000x) | 0 / 0 | 25.277 / 25.560 / 26.552 | 25.56 | 39,124.2 | 53.00 |
| `ActiveRecord` lazy scope chain (1,000x) | 0 / 0 | 31.440 / 33.230 / 34.401 | 33.23 | 30,093.0 | 76.00 |

`ValueRecord` beats `ActiveRecord` across all four workloads: 1.81x faster on `find(id)` (47.90 vs 86.54 us/op, 3.2x fewer allocations), 4.26x faster on `first` (43.47 vs 185.39 us/op), 4.53x faster on `take` (37.86 vs 171.43 us/op), and 1.30x faster on 0-SQL lazy scope chaining (25.56 vs 33.23 us/op, 53 vs 76 allocs/op) using compiler-generated canonical point-lookup templates, bounded per-connection prepared statements (configurable via `prepared_statements: false` for transaction poolers), lock-free schema/predicate caches, and zero-hash `QueryState` spawning.

## Writes and transactions

Single-row writes (`create!`, `update!`, `delete!`, Active Record `destroy!` and `delete`) run 50 iterations per trial inside an already-materialized outer transaction that rolls back after each trial so fixture row counts stay identical across trials. Bulk `insert_all!` inserts 100 rows in a single SQL statement inside a rolled-back transaction. Empty `transaction { nil }` runs 50 standalone calls outside any outer transaction.

| Workload | Queries (app / schema / tx) | Latency ms (min / median / max) | Median ops/s or rows/s | Median allocs/op or /row |
| --- | :---: | :---: | ---: | ---: |
| `ValueRecord` `create!` (50x) | 50 / 0 / 0 | 5.420 / 5.581 / 5.817 | 8,959.0 ops/s | 198.00 /op |
| `ActiveRecord` `create!` (50x) | 50 / 0 / 0 | 20.518 / 21.374 / 22.204 | 2,339.3 ops/s | 168.04 /op |
| `ValueRecord` `update!` (50x) | 50 / 0 / 0 | 5.084 / 5.259 / 5.442 | 9,508.3 ops/s | 121.00 /op |
| `ActiveRecord` `update!` (50x) | 50 / 0 / 0 | 17.386 / 18.258 / 18.462 | 2,738.5 ops/s | 151.00 /op |
| `ValueRecord` `delete!` (50x) | 50 / 0 / 0 | 10.475 / 10.723 / 11.065 | 4,663.0 ops/s | 84.00 /op |
| `ActiveRecord` `destroy!` (50x) | 50 / 0 / 0 | 14.265 / 14.933 / 18.236 | 3,348.3 ops/s | 57.00 /op |
| `ActiveRecord` `delete` (50x) | 50 / 0 / 0 | 13.987 / 14.545 / 15.533 | 3,437.6 ops/s | 57.00 /op |
| `ValueRecord` `transaction { nil }` (50x) | 0 / 0 / 100 | 1.959 / 1.991 / 2.075 | 25,107.8 ops/s | 4.00 /op |
| `ActiveRecord` `transaction { nil }` (50x) | 0 / 0 / 0 | 0.306 / 0.323 / 0.341 | 154,881.2 ops/s | 10.00 /op |
| `ValueRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 1.949 / 1.978 / 2.105 | 50,558.3 rows/s | 31.9 /row |
| `ActiveRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 4.544 / 4.574 / 4.696 | 21,862.6 rows/s | 35.7 /row |

Key observations across writes and transactions:

- **Single-row `create!`, `update!`, and `delete!`:** `ValueRecord` is 3.83x faster on `create!` (5.581 ms vs 21.374 ms), 3.47x faster on `update!` (5.259 ms vs 18.258 ms), and 1.36x–1.39x faster on `delete!` (10.723 ms vs Active Record's 14.545 ms `delete` and 14.933 ms `destroy!`) while still returning a deeply frozen `RETURNING *` snapshot from PostgreSQL on every write. (Active Record also automatically includes `lock_version` checks on `users` because a `lock_version` column exists, whereas `ValueRecord` makes optimistic locking opt-in.)
- **Bulk `insert_all!` (100 rows):** Both execute 1 SQL statement (`RETURNING "id"`), and `ValueRecord` is 2.31x faster (1.978 ms vs 4.574 ms, 50,558 vs 21,863 rows/s) with fewer allocations per row (31.9 vs 35.7).
- **Empty `transaction { nil }`:** Active Record 8.1 defers `BEGIN` lazily until the first SQL statement inside the block, so 50 empty blocks execute 0 SQL statements (0.323 ms). `ValueRecord` intentionally opens and commits each PostgreSQL transaction eagerly (`BEGIN` + `COMMIT`, 100 SQL statements in 1.991 ms, or 39.8 us per real database transaction round-trip) so snapshot timing and transaction instrumentation stay explicit and predictable.

## Repeated `#with` chains

Measured by chaining 10 and 100 `record = record.with(first_name: ...)` calls starting from a hydrated 10-column `User` snapshot and retaining every intermediate snapshot in an array.

| Workload | Latency ms (min / median / max) | Median total allocs | Allocs per `#with` | Retained bytes (all snapshots) | Retained bytes per snapshot | Unchanged attributes shared |
| --- | :---: | ---: | ---: | ---: | ---: | :---: |
| `::Data` 10x `#with` | 0.012 / 0.014 / 0.016 | 41.0 | 4.1 | 1,760 | 176.0 | true |
| `ValueRecord` 10x `#with` | 0.049 / 0.050 / 0.052 | 61.0 | 6.1 | 7,520 | 752.0 | true |
| `::Data` 100x `#with` | 0.078 / 0.079 / 0.086 | 401.0 | 4.0 | 16,840 | 168.4 | true |
| `ValueRecord` 100x `#with` | 0.321 / 0.345 / 0.369 | 601.0 | 6.0 | 75,160 | 751.6 | true |

Scaling from 10 to 100 chained `#with` calls grows memory and allocations strictly linearly: `ValueRecord` uses 6.1 allocations per `#with` at 10 steps and 6.0 at 100 steps, and retains 752.0 B/snapshot at 10 steps vs 751.6 B/snapshot at 100 steps (a 10.0x total memory ratio for 10x snapshots). Unchanged deeply frozen attributes (`bio`, `email`, `last_name`, `created_at`, `updated_at`), `@members`, and the persisted baseline value in `changes[:first_name].first` keep identical `object_id` references across the chain.

## Keyset batching

Measured over the first 200 users (`id: 1..200`) with `batch_size: 50`. Bounded `ValueRecord` uses `User.where(id: 1..200).limit(200).find_in_batches(batch_size: 50)`; bounded `ActiveRecord` uses `User.where(id: 1..200).find_in_batches(batch_size: 50, finish: 200)`. Unbounded calls omit the upper bound. Peak live records are counted via `ObjectSpace.each_object` after `GC.start` inside each batch callback, relative to the pre-scan baseline.

| Workload (N=200, `batch_size: 50`) | Batches yielded | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/row | Peak live user records |
| --- | ---: | :---: | :---: | ---: | ---: |
| `ValueRecord` bounded (`limit(200)`) | 4 | 4 / 0 | 1.438 / 1.495 / 1.790 | 10.0 | 50 |
| `ValueRecord` unbounded | 4 | 5 / 0 | 1.332 / 1.513 / 1.761 | 10.4 | 50 |
| `ActiveRecord` bounded (`finish: 200`) | 4 | 5 / 0 | 2.604 / 2.964 / 3.524 | 17.6 | 100 |
| `ActiveRecord` unbounded | 4 | 5 / 0 | 2.611 / 2.631 / 2.829 | 17.5 | 100 |

When the total row count (200) is an exact multiple of `batch_size` (50), an unbounded keyset scan cannot know the fourth batch was the last without issuing one trailing cursor check, giving 5 queries. With an explicit `limit(200)`, `ValueRecord` stops after the fourth batch in 4 queries (0 schema queries), running 1.98x faster than `ActiveRecord` (1.495 ms vs 2.964 ms) with 43% fewer allocations per row (10.0 vs 17.6) and half the peak live user records (50 vs 100).

## Explicit preloading across page sizes

Measured with `User.includes(:company, :posts).order(:id).limit(n).to_a` at `n = 10`, `50`, and `200`, touching both preloaded associations on every returned user to confirm zero lazy queries.

| Workload | Users / Posts | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/user | Retained bytes/user |
| --- | :---: | :---: | :---: | ---: | ---: |
| `ValueRecord` `limit(10)` | 10 / 30 | 3 / 0 | 1.023 / 1.068 / 1.088 | 84.2 | 4,420.0 |
| `ActiveRecord` `limit(10)` | 10 / 30 | 3 / 0 | 2.199 / 2.314 / 3.939 | 153.6 | 8,389.6 |
| `ValueRecord` `limit(50)` | 50 / 150 | 3 / 0 | 1.877 / 1.934 / 2.134 | 48.9 | 4,052.0 |
| `ActiveRecord` `limit(50)` | 50 / 150 | 3 / 0 | 4.194 / 4.279 / 4.692 | 93.9 | 7,041.1 |
| `ValueRecord` `limit(200)` | 200 / 600 | 3 / 0 | 4.532 / 4.576 / 4.689 | 42.2 | 3,975.0 |
| `ActiveRecord` `limit(200)` | 200 / 600 | 3 / 0 | 9.598 / 9.782 / 9.939 | 82.7 | 6,788.5 |

Query count stays fixed at 3 application queries (1 for `users`, 1 for `companies`, 1 for `posts`) and 0 schema queries across all three page sizes. `ValueRecord` runs 2.14x–2.21x faster than `ActiveRecord` across all three page sizes (4.576 ms vs 9.782 ms at `limit(200)`), allocates ~2x fewer objects per user (42.2 vs 82.7), and retains 41% less memory per preloaded user graph (3,975.0 vs 6,788.5 B/user) by attaching frozen targets directly instead of per-record association proxies.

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
