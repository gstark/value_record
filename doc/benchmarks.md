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
| `ValueRecord 0.1.0` | 55.626 | 34,894 | 1 / 1 | 3 / 2 |
| `ActiveRecord 8.1.4.1` | 79.346 | 36,242 | 1 / 12 | 3 / 4 |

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
| `::Data` baseline (in-memory) | 0 / 0 | 0.090 / 0.094 / 0.118 | 2,122,488.8 | 2.0 | 168.7 | 160 |
| `ValueRecord` warm read | 1 / 0 | 8.345 / 8.401 / 8.867 | 23,807.3 | 175.1 | 1,842.1 | 80 |
| `ValueRecord` `pluck(:id, :email)` | 1 / 0 | 0.705 / 0.734 / 0.865 | 272,633.0 | 10.9 | 255.6 | 40 |
| `ActiveRecord` warm read | 1 / 0 | 1.124 / 1.192 / 1.271 | 167,802.7 | 13.6 | 1,578.8 | 320 |
| `ActiveRecord` `pluck(:id, :email)` | 1 / 0 | 0.763 / 0.793 / 0.898 | 252,297.5 | 5.6 | 296.4 | 40 |

Two design differences explain these numbers:

1. `ActiveRecord` keeps raw PostgreSQL column strings in a lazy `AttributeSet` and delays timestamp parsing and decoding until an attribute reader runs. `ValueRecord` eagerly decodes all 10 columns (including `timestamptz` fields) and deeply freezes the attribute hash and every value during hydration, trading hydration allocations for a 4x smaller shallow object (80 B vs 320 B) and zero mutation.
2. When you only need scalar columns, `ValueRecord`'s `pluck(:id, :email)` skips record hydration and beats `ActiveRecord` on both median latency (0.734 ms vs 0.793 ms) and retained memory (255.6 B/row vs 296.4 B/row).

## Larger hydration scale (`limit(1000)`)

Measured with `User.order(:id).limit(1000).to_a` across 5 trials on the 1,000-user table.

| Workload (N=1,000) | Queries (app / schema) | Latency ms (min / median / max) | Median rows/s | Median allocs/row | Retained bytes/row | Shallow instance bytes |
| --- | :---: | :---: | ---: | ---: | ---: | ---: |
| `ValueRecord` `limit(1000)` | 1 / 0 | 43.374 / 43.642 / 52.550 | 22,913.7 | 174.2 | 1,841.6 | 80 |
| `ActiveRecord` `limit(1000)` | 1 / 0 | 3.061 / 3.126 / 3.307 | 319,871.8 | 13.1 | 1,569.5 | 320 |

Scaling 5x from 200 to 1,000 rows confirms linear per-row hydration cost in `ValueRecord`: allocations stay flat (175.1 to 174.2 allocs/row), retained memory stays flat (1,842.1 to 1,841.6 B/row), and throughput holds steady (23,807 to 22,914 rows/s). Active Record amortizes fixed query setup across more lazy rows and pulls further ahead on raw multi-row hydration throughput (319,872 rows/s vs 22,914 rows/s). For large scans that only need a few columns, `pluck` avoids that hydration cost.

## Hot attribute reader

Measured over 10,000 iterations of `record.id` followed by `record.first_name` on an already-hydrated 10-column user instance (warmed before timing, 0 SQL).

| Engine (N=10,000 ops) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | ---: | ---: | ---: |
| `::Data` | 0.324 / 0.331 / 0.361 | 0.03 | 30,231,573.9 | 0.00 |
| `ValueRecord::Record` | 1.656 / 1.670 / 1.983 | 0.17 | 5,988,655.1 | 2.00 |
| `ActiveRecord 8.1.4.1` | 2.662 / 2.707 / 2.826 | 0.27 | 3,693,987.1 | 0.00 |

`ValueRecord::Record` reads attributes 1.6x faster than `ActiveRecord` (5.99M vs 3.69M ops/s) because values are already decoded in a frozen hash. The 2.00 allocs/op on `ValueRecord::Record` (1 per reader call) comes from `Record.sync_attribute_readers` defining readers with a `define_method` closure, which allocates one internal `T_IMEMO` environment per call in Ruby 3.4. Both `::Data` (C struct readers) and `ActiveRecord` (`class_eval`-defined readers) allocate 0.00 objects per op on warm reads.

## In-memory instantiation (`Model.new`)

Measured over 1,000 iterations of `Model.new(first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)` (with `::Data.new` supplying `nil` for the remaining 6 columns of the 10-field type), 0 SQL.

| Engine (N=1,000 ops) | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/obj |
| --- | :---: | :---: | ---: | ---: | ---: |
| `::Data.new` | 0 / 0 | 0.535 / 0.601 / 0.734 | 0.60 | 1,662,756.4 | 2.00 |
| `ValueRecord.new` | 0 / 0 | 15.167 / 15.435 / 15.890 | 15.43 | 64,789.1 | 82.00 |
| `ActiveRecord.new` | 0 / 0 | 9.801 / 9.889 / 11.036 | 9.89 | 101,122.4 | 24.00 |

`ActiveRecord.new` clones a prebuilt default `AttributeSet` and is 1.56x faster with 3.4x fewer allocations than `ValueRecord.new`. `ValueRecord.new` validates keys against schema members, casts every field through its type codec, and deeply freezes the resulting attribute hash and member list on every call.

## Single-row point lookups and lazy relation chaining

Point lookups (`User.find(1)`, `User.first`, `User.take`) run 100 iterations per trial (100 application queries, 0 schema queries). Lazy chaining builds `User.active.where.not(email: nil).order(:id).limit(10)` 1,000 times per trial without executing SQL.

| Workload | Queries (app / schema) | Latency ms (min / median / max) | Median us/op | Median ops/s | Median allocs/op |
| --- | :---: | :---: | ---: | ---: | ---: |
| `ValueRecord` `User.find(id)` (100x) | 100 / 0 | 20.951 / 21.063 / 21.551 | 210.63 | 4,747.6 | 404.10 |
| `ActiveRecord` `User.find(id)` (100x) | 100 / 0 | 8.339 / 8.781 / 10.038 | 87.81 | 11,387.8 | 58.00 |
| `ValueRecord` `User.first` (100x) | 100 / 0 | 18.150 / 18.691 / 18.848 | 186.91 | 5,350.2 | 375.10 |
| `ActiveRecord` `User.first` (100x) | 100 / 0 | 14.151 / 14.847 / 16.886 | 148.47 | 6,735.4 | 128.00 |
| `ValueRecord` `User.take` (100x) | 100 / 0 | 15.536 / 16.356 / 17.160 | 163.56 | 6,113.9 | 334.10 |
| `ActiveRecord` `User.take` (100x) | 100 / 0 | 10.445 / 10.527 / 11.801 | 105.27 | 9,499.7 | 89.00 |
| `ValueRecord` lazy scope chain (1,000x) | 0 / 0 | 45.309 / 45.582 / 46.844 | 45.58 | 21,938.3 | 148.00 |
| `ActiveRecord` lazy scope chain (1,000x) | 0 / 0 | 28.034 / 28.754 / 29.742 | 28.75 | 34,778.0 | 76.00 |

Active Record wins across point lookups and relation construction. For `find(id)`, Active Record reuses a cached `StatementCache` query plan (87.81 us/op vs 210.63 us/op), while `ValueRecord` compiles a fresh Arel AST per lookup and eagerly decodes and deeply freezes the returned row. On `first` and `take`, the gap narrows (186.91 vs 148.47 us/op and 163.56 vs 105.27 us/op) because Active Record builds a full relation before executing. On lazy scope chaining, both engines execute 0 SQL; `ValueRecord` allocates more per chain (148 vs 76 allocs/op) because every intermediate `Relation` and clause collection is deeply frozen.

## Writes and transactions

Single-row writes (`create!`, `update!`, `delete!`, Active Record `destroy!` and `delete`) run 50 iterations per trial inside an already-materialized outer transaction that rolls back after each trial so fixture row counts stay identical across trials. Bulk `insert_all!` inserts 100 rows in a single SQL statement inside a rolled-back transaction. Empty `transaction { nil }` runs 50 standalone calls outside any outer transaction.

| Workload | Queries (app / schema / tx) | Latency ms (min / median / max) | Median ops/s or rows/s | Median allocs/op or /row |
| --- | :---: | :---: | ---: | ---: |
| `ValueRecord` `create!` (50x) | 50 / 0 / 0 | 11.346 / 11.827 / 15.420 | 4,227.7 ops/s | 519.20 /op |
| `ActiveRecord` `create!` (50x) | 50 / 0 / 0 | 15.921 / 16.056 / 16.507 | 3,114.2 ops/s | 168.04 /op |
| `ValueRecord` `update!` (50x) | 50 / 0 / 0 | 13.602 / 13.872 / 14.134 | 3,604.5 ops/s | 449.20 /op |
| `ActiveRecord` `update!` (50x) | 50 / 0 / 0 | 15.777 / 16.507 / 17.226 | 3,029.1 ops/s | 151.00 /op |
| `ValueRecord` `delete!` (50x) | 50 / 0 / 0 | 18.349 / 18.948 / 19.315 | 2,638.8 ops/s | 483.20 /op |
| `ActiveRecord` `destroy!` (50x) | 50 / 0 / 0 | 13.201 / 13.542 / 15.179 | 3,692.2 ops/s | 57.00 /op |
| `ActiveRecord` `delete` (50x) | 50 / 0 / 0 | 12.151 / 13.091 / 14.158 | 3,819.5 ops/s | 57.00 /op |
| `ValueRecord` `transaction { nil }` (50x) | 0 / 0 / 100 | 2.023 / 2.059 / 2.103 | 24,279.7 ops/s | 16.00 /op |
| `ActiveRecord` `transaction { nil }` (50x) | 0 / 0 / 0 | 0.303 / 0.323 / 0.360 | 154,991.7 ops/s | 10.00 /op |
| `ValueRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 2.220 / 2.263 / 2.394 | 44,192.0 rows/s | 44.3 /row |
| `ActiveRecord` `insert_all!` (100 rows) | 1 / 0 / 0 | 4.619 / 4.739 / 4.958 | 21,099.5 rows/s | 35.7 /row |

Key observations across writes and transactions:

- **Single-row `create!` and `update!`:** `ValueRecord` is 1.36x faster on `create!` (11.827 ms vs 16.056 ms) and 1.19x faster on `update!` (13.872 ms vs 16.507 ms) because it has no callback, validation, or implicit timestamp machinery. It allocates more Ruby objects per op because both operations return a full `RETURNING *` deeply frozen snapshot. (Active Record also automatically includes `lock_version` checks on `users` because a `lock_version` column exists, whereas `ValueRecord` makes optimistic locking opt-in.)
- **Single-row `delete!`:** `ActiveRecord` `destroy!` (13.542 ms) and `delete` (13.091 ms) are faster than `ValueRecord.delete!` (18.948 ms) because `ValueRecord.delete!` runs `DELETE ... RETURNING *` and hydrates a frozen unpersisted snapshot from the deleted row, while Active Record omits `RETURNING *` and mutates the existing object.
- **Bulk `insert_all!` (100 rows):** Both execute 1 SQL statement (`RETURNING "id"`), and `ValueRecord` is 2.09x faster (2.263 ms vs 4.739 ms, 44,192 vs 21,100 rows/s).
- **Empty `transaction { nil }`:** Active Record 8.1 defers `BEGIN` lazily until the first SQL statement inside the block, so 50 empty blocks execute 0 SQL statements (0.323 ms). `ValueRecord` eagerly opens and commits each PostgreSQL transaction (`BEGIN` + `COMMIT`, 100 SQL statements in 2.059 ms, or 41.2 us per real database transaction round-trip).

## Repeated `#with` chains

Measured by chaining 10 and 100 `record = record.with(first_name: ...)` calls starting from a hydrated 10-column `User` snapshot and retaining every intermediate snapshot in an array.

| Workload | Latency ms (min / median / max) | Median total allocs | Allocs per `#with` | Retained bytes (all snapshots) | Retained bytes per snapshot | Unchanged attributes shared |
| --- | :---: | ---: | ---: | ---: | ---: | :---: |
| `::Data` 10x `#with` | 0.015 / 0.021 / 0.026 | 41.0 | 4.1 | 1,760 | 176.0 | true |
| `ValueRecord` 10x `#with` | 0.074 / 0.081 / 0.082 | 141.0 | 14.1 | 9,520 | 952.0 | true |
| `::Data` 100x `#with` | 0.075 / 0.077 / 0.077 | 401.0 | 4.0 | 16,840 | 168.4 | true |
| `ValueRecord` 100x `#with` | 0.459 / 0.493 / 0.512 | 1,401.0 | 14.0 | 95,160 | 951.6 | true |

Scaling from 10 to 100 chained `#with` calls grows memory and allocations strictly linearly: `ValueRecord` uses 14.1 allocations per `#with` at 10 steps and 14.0 at 100 steps, and retains 952.0 B/snapshot at 10 steps vs 951.6 B/snapshot at 100 steps (a 10.0x total memory ratio for 10x snapshots). Unchanged deeply frozen attributes (`bio`, `email`, `last_name`, `created_at`, `updated_at`) keep identical `object_id` references across the chain, and the persisted baseline value in `changes[:first_name].first` stays shared without duplicating the baseline hash.

## Keyset batching

Measured over the first 200 users (`id: 1..200`) with `batch_size: 50`. Bounded `ValueRecord` uses `User.where(id: 1..200).limit(200).find_in_batches(batch_size: 50)`; bounded `ActiveRecord` uses `User.where(id: 1..200).find_in_batches(batch_size: 50, finish: 200)`. Unbounded calls omit the upper bound. Peak live records are counted via `ObjectSpace.each_object` after `GC.start` inside each batch callback, relative to the pre-scan baseline.

| Workload (N=200, `batch_size: 50`) | Batches yielded | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/row | Peak live user records |
| --- | ---: | :---: | :---: | ---: | ---: |
| `ValueRecord` bounded (`limit(200)`) | 4 | 4 / 0 | 9.280 / 9.425 / 10.710 | 179.3 | 50 |
| `ValueRecord` unbounded | 4 | 5 / 0 | 9.551 / 9.801 / 9.904 | 180.5 | 50 |
| `ActiveRecord` bounded (`finish: 200`) | 4 | 5 / 0 | 2.676 / 2.743 / 3.055 | 17.6 | 100 |
| `ActiveRecord` unbounded | 4 | 5 / 0 | 2.805 / 2.948 / 3.095 | 17.5 | 100 |

When the total row count (200) is an exact multiple of `batch_size` (50), an unbounded keyset scan cannot know the fourth batch was the last without issuing one trailing cursor check, giving 5 queries. With an explicit `limit(200)`, `ValueRecord` stops after the fourth batch in 4 queries (0 schema queries). `ActiveRecord` still issues the fifth probe query even with `finish: 200`.

Peak live `ValueRecord` instances stay at 50 (one batch) across the 200-row scan, confirming earlier batches become eligible for garbage collection as iteration advances.

## Explicit preloading across page sizes

Measured with `User.includes(:company, :posts).order(:id).limit(n).to_a` at `n = 10`, `50`, and `200`, touching both preloaded associations on every returned user to confirm zero lazy queries.

| Workload | Users / Posts | Queries (app / schema) | Latency ms (min / median / max) | Median allocs/user | Retained bytes/user |
| --- | :---: | :---: | :---: | ---: | ---: |
| `ValueRecord` `limit(10)` | 10 / 30 | 3 / 0 | 3.385 / 3.607 / 3.795 | 972.5 | 5,252.0 |
| `ActiveRecord` `limit(10)` | 10 / 30 | 3 / 0 | 2.431 / 2.693 / 3.556 | 153.6 | 8,389.6 |
| `ValueRecord` `limit(50)` | 50 / 150 | 3 / 0 | 10.387 / 10.591 / 11.448 | 789.7 | 4,848.8 |
| `ActiveRecord` `limit(50)` | 50 / 150 | 3 / 0 | 3.445 / 3.480 / 3.626 | 93.9 | 7,041.1 |
| `ValueRecord` `limit(200)` | 200 / 600 | 3 / 0 | 39.726 / 39.860 / 40.646 | 755.4 | 4,767.0 |
| `ActiveRecord` `limit(200)` | 200 / 600 | 3 / 0 | 9.540 / 9.820 / 10.422 | 82.7 | 6,788.5 |

Query count stays fixed at 3 application queries (1 for `users`, 1 for `companies`, 1 for `posts`) and 0 schema queries across all three page sizes. Because `ValueRecord` attaches preloaded targets directly in a frozen hash instead of per-record `ActiveRecord` association proxies and collection proxies, `ValueRecord` retains 30% less memory per preloaded user graph at `limit(200)` (4,767.0 B/user vs 6,788.5 B/user).

## Verified invariants

Every run of `benchmarks/record_benchmark.rb` checks all 13 invariants and exits non-zero if any fail:

- **Zero accidental persistence methods:** `ValueRecord::Record` instances expose 22 non-Object public methods (+7 over `::Data`) and 0 persistence, callback, validation, or query methods.
- **Zero per-row schema queries:** Warm 200-row reads, warm 1,000-row reads, warm `pluck`, warm keyset batches, and warm preloads execute 0 schema queries regardless of row count.
- **Zero SQL on hot attribute reads and lazy chaining:** Reading `record.id` and `record.first_name` executes 0 SQL (with 0 allocations on `::Data`), and chaining `User.active.where.not(email: nil).order(:id).limit(10)` executes 0 SQL on both engines.
- **Exact query counts on point lookups and writes:** `find(id)`, `first`, `take`, `create!`, `update!`, and `delete!` (plus Active Record `destroy!` and `delete`) each execute 1 application query per operation with 0 schema queries, and bulk `insert_all!` executes 1 application query for 100 rows.
- **Deterministic fixture preservation:** Write benchmarks run inside rolled-back transactions and verify the seeded `users` row count is unchanged afterward.
- **Constant preload query count below batch limit:** `User.includes(:company, :posts).order(:id).limit(n).to_a` executes 3 application queries at `limit(10)`, `limit(50)`, and `limit(200)` on both engines.
- **Linear `#with` chains with structural sharing:** 10x and 100x `#with` chains preserve object identity for unchanged attributes and baseline values with constant per-step allocations and retained bytes.
- **Bounded keyset batching:** Bounded `find_in_batches(batch_size: 50)` executes 4 queries across 200 users and keeps peak live user instances bounded to 50.
- **Dependency isolation:** The main `ValueRecord` benchmark process loads no `rails`, `activerecord`, `activemodel`, `activesupport`, or `sequel` files or gems.
