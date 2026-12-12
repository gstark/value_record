# Record size, allocations, and query costs

This report measures `ValueRecord::Record` memory footprint, object allocations, read latency, repeated `#with` updates, keyset batching, and association preloading against pure Ruby `::Data` and an isolated `ActiveRecord` 8.1.4.1 subprocess.

## Environment and reproduction

- **Ruby:** `ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM [x86_64-linux]`
- **PostgreSQL:** `17.12 (Ubuntu 17.12-1.pgdg24.04+1)`
- **OS and CPU:** Linux `6.12.115` (`x86_64`), AMD EPYC 9554P (16 vCPUs)
- **Libraries:** `ValueRecord 0.1.0` in the main process, `ActiveRecord 8.1.4.1` in an isolated subprocess loaded from `gemfiles/reference.gemfile`
- **Measurement tools:** Ruby standard library only (`Process.clock_gettime(Process::CLOCK_MONOTONIC)`, `GC.stat(:total_allocated_objects)`, `ObjectSpace.memsize_of`, and `ObjectSpace.memsize_of_all`). No external benchmark gems.

Run the benchmark against an isolated temporary PostgreSQL database that drops on exit:

```bash
TMPDB="value_record_test_bench"
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@3.4.13 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT
VALUE_RECORD_TEST_DB="$TMPDB" TRIALS=5 mise x ruby@3.4.13 -- bundle exec ruby -Ilib -Ispec benchmarks/record_benchmark.rb
```

Pass `--json` (or `OUTPUT_JSON=1`) for machine-readable output, or `SKIP_AR=1` (or `--skip-ar`) when `gemfiles/reference.gemfile` is not installed.

## Fixture sizes

The harness seeds a deterministic PostgreSQL dataset before each run:

- **Companies:** 10 rows
- **Users:** 200 rows (10 columns: `id`, `company_id`, `first_name`, `last_name`, `email`, `active`, `lock_version`, `bio`, `created_at`, `updated_at`)
- **Posts:** 600 rows (3 posts per user)
- **Batch size:** 50 users per keyset batch
- **Preload page sizes:** `limit(10)`, `limit(50)`, and `limit(200)` (all below the 1,000-key preload batch limit)
- **Steady-state trials:** 5 timed and allocation-counted runs per workload after warming schema caches and code paths, reporting `min / median / max`

## Startup and cold costs

Initial `require` cost is measured in a fresh Ruby process for each library. Cold query counts measure the first read (`User.order(:id).to_a`) and first preload (`User.includes(:company, :posts).order(:id).limit(10).to_a`) before any table schema is cached.

| Engine | Require (ms) | Require allocations | Cold read (app / schema queries) | Cold preload (app / schema queries) |
| --- | ---: | ---: | :---: | :---: |
| `ValueRecord 0.1.0` | 57.107 | 34,852 | 1 / 1 | 3 / 2 |
| `ActiveRecord 8.1.4.1` | 81.919 | 36,245 | 1 / 12 | 3 / 4 |

`ValueRecord` runs 1 catalog query per table on first touch: 1 for `users` on the first read, then 2 more for `companies` and `posts` on the first preload (3 schema queries total across 3 tables). Subsequent queries on those tables run 0 schema queries.

## Public instance method comparison

All three classes represent the 10-column `users` table, with `belongs_to :company` and `has_many :posts` declared on both `ValueRecord::Record` and `ActiveRecord::Base`.

| Class | `public_instance_methods(false)` | `public_instance_methods - Object` | Total public instance methods | Forbidden persistence methods |
| --- | ---: | ---: | ---: | :---: |
| `::Data` (10 fields) | 10 | 15 | 68 | 0 |
| `ValueRecord::Record` | 0 | 22 | 75 | 0 |
| `ActiveRecord::Base` (8.1.4.1) | 6 | 522 | 592 | n/a |

`ValueRecord::Record` defines generated column readers in an included `GeneratedReaders` module rather than directly on the subclass, so `BenchUser.public_instance_methods(false)` is 0 and domain methods defined on a model subclass always take precedence. (`ValueRecord::Record.public_instance_methods(false)` has 18 methods.)

Compared to `::Data`, a `ValueRecord::Record` instance adds 7 non-Object public methods:

`association`, `association_loaded?`, `changed?`, `changes`, `loaded_associations`, `new_record?`, `persisted?`.

Declaring `belongs_to` and `has_many` adds zero instance methods because loaded associations are read through `association(:name)` rather than generated proxy accessors. Checking `BenchUser` instances against persistence, callback, validation, and query method names (`save`, `save!`, `update`, `update!`, `destroy`, `destroy!`, `delete`, `reload`, `touch`, `toggle!`, `increment!`, `decrement!`, `valid?`, `invalid?`, `errors`, `before_save`, `after_save`, `where`, `find`, `pluck`, `connection`) finds 0 matches.

## Warm reads, scalar pluck, and `::Data` baseline

Measured over all 200 user rows with warm schema caches across 5 trials. `::Data baseline` constructs 200 `Data.define` instances in memory from the already-decoded attribute hashes of those same 200 rows.

| Workload (N=200) | Queries (app / schema) | Latency ms (min / median / max) | Median rows/s | Median allocs/row | Retained bytes/row | Shallow instance bytes |
| --- | :---: | :---: | ---: | ---: | ---: | ---: |
| `::Data` baseline (in-memory) | 0 / 0 | 0.083 / 0.087 / 0.092 | 2,288,093.9 | 2.0 | 168.7 | 160 |
| `ValueRecord` warm read | 1 / 0 | 8.481 / 8.609 / 8.961 | 23,230.5 | 191.0 | 1,842.9 | 80 |
| `ValueRecord` `pluck(:id, :email)` | 1 / 0 | 0.687 / 0.740 / 0.863 | 270,307.9 | 10.8 | 255.6 | 40 |
| `ActiveRecord` warm read | 1 / 0 | 1.230 / 1.431 / 1.658 | 139,786.8 | 13.6 | 1,578.8 | 320 |
| `ActiveRecord` `pluck(:id, :email)` | 1 / 0 | 0.905 / 0.933 / 1.084 | 214,258.0 | 5.6 | 296.4 | 40 |

Two implementation choices explain the gap between `ValueRecord` and `ActiveRecord` on `User.order(:id).to_a`:

1. `ActiveRecord` stores raw PostgreSQL column strings inside a lazy `AttributeSet` and defers timestamp parsing and value decoding until an attribute reader is called. `ValueRecord` eagerly decodes every column (including `timestamptz` fields) and deeply freezes the attribute hash and values during hydration.
2. When no record objects are needed, `ValueRecord`'s `pluck(:id, :email)` skips record instantiation and runs faster than `ActiveRecord`'s `pluck` (0.740 ms vs 0.933 ms median) while retaining less memory (255.6 B/row vs 296.4 B/row).

## Repeated `#with` chains

Measured by chaining 10 and 100 `record = record.with(first_name: ...)` calls starting from a hydrated 10-column `User` snapshot and retaining every intermediate snapshot in an array.

| Workload | Latency ms (min / median / max) | Median total allocs | Allocs per `#with` | Retained bytes (all snapshots) | Retained bytes per snapshot | Unchanged attributes shared |
| --- | :---: | ---: | ---: | ---: | ---: | :---: |
| `::Data` 10x `#with` | 0.012 / 0.013 / 0.020 | 41.0 | 4.1 | 1,760 | 176.0 | true |
| `ValueRecord` 10x `#with` | 0.071 / 0.075 / 0.080 | 141.0 | 14.1 | 9,520 | 952.0 | true |
| `::Data` 100x `#with` | 0.075 / 0.075 / 0.084 | 401.0 | 4.0 | 16,840 | 168.4 | true |
| `ValueRecord` 100x `#with` | 0.439 / 0.445 / 0.526 | 1,401.0 | 14.0 | 95,160 | 951.6 | true |

Scaling from 10 to 100 chained `#with` calls grows memory and allocations strictly linearly: `ValueRecord` uses 14.1 allocations per `#with` at 10 steps and 14.0 at 100 steps, and retains 952.0 B/snapshot at 10 steps vs 951.6 B/snapshot at 100 steps (a 10.0x total memory ratio for 10x snapshots). Unchanged deeply frozen attributes (`bio`, `email`, `last_name`, `created_at`, `updated_at`) keep identical `object_id` references across the chain, and the original persisted baseline value reported in `changes[:first_name].first` stays shared without duplicating the baseline hash.

## Keyset batching

Measured over all 200 users with `batch_size: 50`. Bounded `ValueRecord` uses `User.limit(200).find_in_batches(batch_size: 50)`; bounded `ActiveRecord` uses `User.find_in_batches(batch_size: 50, finish: 200)`. Unbounded calls scan without an upper bound. Peak live records are counted via `ObjectSpace.each_object` after `GC.start` inside each batch callback, relative to the pre-scan baseline.

| Workload (`batch_size: 50`) | Batches yielded | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/row | Peak live user records |
| --- | ---: | :---: | :---: | ---: | ---: |
| `ValueRecord` bounded (`limit(200)`) | 4 | 4 / 0 | 9.342 / 9.426 / 10.487 | 194.6 | 50 |
| `ValueRecord` unbounded | 4 | 5 / 0 | 9.509 / 9.531 / 9.896 | 195.6 | 50 |
| `ActiveRecord` bounded (`finish: 200`) | 4 | 5 / 0 | 2.749 / 2.818 / 3.081 | 17.3 | 100 |
| `ActiveRecord` unbounded | 4 | 5 / 0 | 2.742 / 3.145 / 3.988 | 17.1 | 100 |

When the total row count (200) is an exact multiple of `batch_size` (50), an unbounded keyset scan cannot know the fourth batch was the last without issuing one trailing cursor check (`WHERE id > 200 LIMIT 50`), giving 5 queries. With an explicit `limit(200)` or `finish: 200`, `ValueRecord` stops after the fourth batch in 4 queries (0 schema queries). `ActiveRecord` still issues the fifth probe query even with `finish: 200`.

Peak live `ValueRecord` instances stay at 50 (one batch) across the 200-row scan, confirming earlier batches are eligible for garbage collection as iteration advances.

## Explicit preloading across page sizes

Measured with `User.includes(:company, :posts).order(:id).limit(n).to_a` at `n = 10`, `50`, and `200`, touching both preloaded associations on every returned user to confirm zero lazy queries.

| Workload | Users / Posts | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/user | Retained bytes/user |
| --- | :---: | :---: | :---: | ---: | ---: |
| `ValueRecord` `limit(10)` | 10 / 30 | 3 / 0 | 3.140 / 3.230 / 3.317 | 1,068.5 | 5,252.0 |
| `ActiveRecord` `limit(10)` | 10 / 30 | 3 / 0 | 2.241 / 2.573 / 2.658 | 153.6 | 8,389.6 |
| `ValueRecord` `limit(50)` | 50 / 150 | 3 / 0 | 10.580 / 10.722 / 12.690 | 872.9 | 4,848.8 |
| `ActiveRecord` `limit(50)` | 50 / 150 | 3 / 0 | 3.680 / 3.856 / 4.757 | 93.9 | 7,041.1 |
| `ValueRecord` `limit(200)` | 200 / 600 | 3 / 0 | 41.407 / 41.813 / 42.977 | 836.2 | 4,767.0 |
| `ActiveRecord` `limit(200)` | 200 / 600 | 3 / 0 | 8.996 / 9.212 / 10.488 | 82.7 | 6,788.5 |

Query count stays fixed at 3 application queries (1 for `users`, 1 for `companies`, 1 for `posts`) and 0 schema queries across all three page sizes. Because `ValueRecord` stores preloaded targets directly in a frozen hash instead of per-record `ActiveRecord` association proxies and collection proxies, `ValueRecord` retains 30% less memory per preloaded user graph at `limit(200)` (4,767.0 B/user vs 6,788.5 B/user).

## Verified invariants

Every run of `benchmarks/record_benchmark.rb` checks and exits non-zero if any of these invariants fail:

- **Zero accidental persistence methods:** `ValueRecord::Record` instances expose 22 non-Object public methods (+7 over `::Data`) and 0 persistence, callback, validation, or query methods.
- **Zero per-row schema queries:** Warm reads, warm `pluck`, warm keyset batches, and warm preloads execute 0 schema queries regardless of row count.
- **Constant preload query count below batch limit:** `User.includes(:company, :posts).order(:id).limit(n).to_a` executes 3 application queries at `limit(10)`, `limit(50)`, and `limit(200)`.
- **Linear `#with` chains with structural sharing:** 10x and 100x `#with` chains preserve object identity for unchanged attributes and baseline values with constant per-step allocations and retained bytes.
- **Bounded keyset batching:** Bounded `find_in_batches(batch_size: 50)` executes 4 queries across 200 users and keeps peak live user instances bounded to 50.
- **Dependency isolation:** The main `ValueRecord` benchmark process loads no `rails`, `activerecord`, `activemodel`, `activesupport`, or `sequel` files or gems.
