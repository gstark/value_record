# ValueRecord

ValueRecord is a Ruby library for PostgreSQL that pairs Active Record-style query composition with immutable Ruby value objects. Queries read from PostgreSQL, persistence lives on model classes, associations load only when explicitly requested, and reading any attribute or association on a returned value never issues SQL.

Runtime dependencies are `pg` (`>= 1.5, < 2.0`) and `bigdecimal`. ValueRecord has no runtime dependency on Rails, Active Record, Active Model, Active Support, or Sequel.

## Design goals

- **Immutable snapshots.** Every returned `ValueRecord::Record` follows Ruby `Data` value semantics: frozen attributes, equality by class and values, `#with` for copy-on-write edits, and `#changes` tracking against the persisted baseline. Instances have no `save`, `update`, `destroy`, or `reload` methods.
- **Composable, lazy relations.** `ValueRecord::Relation` objects are deeply frozen and reusable. Building a relation runs zero SQL until you materialize rows, read scalars, compute an aggregate, or execute a bulk write.
- **Explicit associations.** `preload` and `includes` load associations in batched queries and attach frozen values to each snapshot. Reading an unloaded association raises `ValueRecord::Associations::AssociationNotLoadedError` with zero SQL.
- **Explicit SQL and write boundaries.** Raw SQL strings are rejected in `where`, `select`, and `order` (`ArgumentError`, zero SQL); bound expressions use `ValueRecord::SqlExpression`. Unfiltered `update_all` and `delete_all` require `allow_unfiltered: true`.
- **No hidden lifecycle magic.** There are no callbacks, model validations, `default_scope`, or implicit timestamp mutations.

## Installation and requirements

- **Ruby:** `>= 3.2.0` (CI tests Ruby 3.2 and 3.4)
- **PostgreSQL:** PostgreSQL 17 in CI
- **Runtime gems:** `pg` (`>= 1.5, < 2.0`) and `bigdecimal`

Add ValueRecord to your `Gemfile`:

```ruby
gem "value_record"
```

Or build and install the gem locally from this repository:

```bash
gem build value_record.gemspec
gem install ./value_record-0.1.0.gem
```

The packaged gem includes `lib/**/*.rb`, `README.md`, `LICENSE.txt`, and `THIRD_PARTY_NOTICES.md`.

## Setup and model declarations

Requiring `value_record` does not load `pg` or open a PostgreSQL connection. Defining models, associations, and scopes performs zero boot-time database I/O; table metadata is read once per table on first use and cached in `Schema::Cache`.

Configure an adapter from a `ValueRecord::Config` (owned connection pool, closed with `adapter.close`) or wrap an existing `PG::Connection` (borrowed connection; caller retains ownership):

```ruby
require "value_record"

# Owned connection pool:
config = ValueRecord::Config.new(
  url: ENV.fetch("DATABASE_URL"),
  pool_size: 5,
  checkout_timeout: 5.0
)
adapter = ValueRecord::Adapter.from_config(config)

# Or borrow an existing PG::Connection:
# adapter = ValueRecord::Adapter.from_connection(pg_conn)

class ApplicationRecord < ValueRecord::Record
  self.adapter = adapter
end

# Release owned pool connections on shutdown:
adapter.close
```

Declare tables, primary keys, opt-in optimistic locking, associations, named scopes, and domain methods on subclasses of `ValueRecord::Record`:

```ruby
class Company < ApplicationRecord
  has_many :users
end

class User < ApplicationRecord
  table_name :users
  primary_key :id
  optimistic_locking true

  belongs_to :company
  has_many :posts
  has_one :latest_post, class_name: "Post", foreign_key: :user_id

  scope :active, -> { where(active: true) }
  scope :for_company, ->(company_id) { where(company_id: company_id) }

  def full_name
    "#{first_name} #{last_name}"
  end
end

class Post < ApplicationRecord
  belongs_to :user
  scope :published, -> { where(published: true) }
end
```

`table_name` defaults to the pluralized, underscored class name (`User` -> `"users"`, `Company` -> `"companies"`). `primary_key` defaults to `:id` (and can also be read from PostgreSQL catalog metadata).

## Reading, filtering, and query composition

Relations support Active Record-style finders, existence checks, predicates, combinators, ordering, pagination, and named scopes:

```ruby
# Single and multi-key finders:
User.find(42)
User.find([42, 43])
User.find_by(email: "sam@example.com")
User.find_by!(email: "sam@example.com")

# Ordered and unordered fetchers (+ bang forms raising ValueRecord::RecordNotFound):
User.first
User.first(2)
User.last!
User.take!

# Existence predicates:
User.active.exists?
User.exists?(42)
User.where(email: nil).any?
User.where(active: false).none?
User.none.empty?
```

Compose filters with `where`, `where.not`, arrays, ranges, relation subqueries, `or`, `and`, `merge`, `rewhere`, `unscope`, `except`, `none`, `order`, `reorder`, `reverse_order`, `limit`, `offset`, and `distinct`:

```ruby
published_author_ids = Post.published.select(:user_id)

relation = User.active
  .where(company_id: [1, 2], id: 40..50)
  .where.not(email: nil)
  .where(id: published_author_ids)
  .order(last_name: :asc, id: :desc)
  .limit(20)
  .offset(0)
  .distinct

User.where(company_id: 1).or(User.where(company_id: 2)).and(User.where(active: true))
User.active.merge(User.order(:id))
User.where(active: false).rewhere(active: true)
relation.unscope(:limit, :offset).except(:distinct)
relation.reorder(id: :asc).reverse_order
User.none
```

### Safe SQL expression boundary

Raw SQL strings passed to `where`, `select`, or `order` raise `ArgumentError` with zero SQL executed. Wrap trusted SQL fragments in `ValueRecord::SqlExpression` and pass all values as positional (`?`) or named (`:name`) binds:

```ruby
summary_expr = ValueRecord::SqlExpression.new("COALESCE(bio, ?) AS summary", "none")
User.select(:id, summary_expr).where(active: true).order(:id).to_a

User.where(
  ValueRecord::SqlExpression.new("LOWER(first_name) = :name", name: "sam")
).to_a
```

## Projections, scalar readers, aggregates, and batching

### Partial selects and `ValueRecord::Projection`

`select` and `reselect` return deeply frozen `ValueRecord::Projection` values whenever a query selects a subset of columns or computed aliases. Unrequested columns are omitted rather than filled with `nil`: calling a missing reader raises `NoMethodError`, `fetch(:missing)` raises `KeyError`, and passing a projection to `User.update!` raises `TypeError` with zero SQL.

```ruby
rows = User.select(:id, :email).order(:id).to_a
first_row = rows.first

first_row.is_a?(ValueRecord::Projection) # => true
first_row.id                             # => 42
first_row[:email]                        # => "sam@example.com"
first_row.key?(:first_name)              # => false

# Replace or clear the projection:
User.select(:id, :email).reselect(:first_name).to_a
User.select(:id, :email).reselect.to_a
```

### Scalar readers

`pluck`, `pick`, and `ids` decode PostgreSQL values directly through type codecs without constructing `Record` instances:

```ruby
User.active.order(:id).pluck(:email)
User.order(:id).pluck(:id, :email)
User.order(:id).pick(:email)
User.active.order(:id).ids
```

### Aggregates and grouping

```ruby
User.count
User.active.count
User.sum(:id)
User.minimum(:id)
User.maximum(:id)
User.average(:id)

User.group(:company_id)
  .having(ValueRecord::SqlExpression.new("COUNT(*) >= ?", 2))
  .count
```

### Keyset batching

`find_each` and `find_in_batches` iterate by primary-key cursor with `start:`, `finish:`, `batch_size:`, and `order:` (`:asc` or `:desc`). Relations with an existing `order` or `offset` raise `ArgumentError` with zero SQL so the cursor controls the scan.

```ruby
User.active.find_each(batch_size: 100, start: 1, finish: 500, order: :asc) do |user|
  puts user.id
end

User.find_in_batches(batch_size: 50, order: :desc) do |batch|
  puts batch.size
end
```

## Joins and explicit eager preloading

### Joins and association filters

`joins` and `left_joins` (`left_outer_joins`) accept direct association names, arrays, and nested hashes, generating deterministic PostgreSQL aliases for repeated or self-referential joins. Use `where.missing` and `where.associated` for absence and presence filters, and `merge` to apply a foreign model's scope onto an explicitly joined table:

```ruby
# Inner and outer joins, nested paths, and foreign scope merge:
User.joins(:posts).merge(Post.published).distinct.order(:id).to_a
Company.joins(users: :posts).distinct.order(:id).to_a
User.left_joins(:company, :posts).order(:id).to_a

# Association presence and absence helpers:
User.where.missing(:posts).order(:id).to_a
User.where.associated(:company).order(:id).to_a
```

### Explicit eager loading with `preload` and `includes`

`preload` and `includes` execute one primary query followed by one batched `IN ($1, ...)` query per association level, then attach frozen targets to each returned record. Reading a loaded association runs zero SQL; reading an unloaded association raises `ValueRecord::Associations::AssociationNotLoadedError` with zero SQL.

```ruby
users = User.includes(:company, posts: :user).order(:id).to_a
sam = users.first

sam.association_loaded?(:company) # => true
sam.association_loaded?(:posts)   # => true
sam.association(:company).name    # => "North Press" (0 SQL)
sam.association(:posts).map(&:id) # => [1, 2] (0 SQL)

# Unloaded associations never lazy-load:
bare_user = User.find(42)
begin
  bare_user.association(:company)
rescue ValueRecord::Associations::AssociationNotLoadedError => error
  error.message
end
```

Because preloaded values are deeply frozen snapshots, you can traverse an entire loaded graph offline after calling `adapter.close` (see [doc/examples/offline_preloaded_graph.rb](doc/examples/offline_preloaded_graph.rb)).

**Explicit join rule:** `includes` and `preload` never infer a SQL `LEFT OUTER JOIN` from `where` conditions. Filtering on an included table without an explicit `.joins(...)` or `.left_joins(...)` raises `ArgumentError` with zero SQL. Pair them explicitly when you want both parent filtering and preloaded children:

```ruby
authors = User.joins(:posts)
  .where(posts: {published: true})
  .distinct
  .includes(:company, :posts)
  .order(:id)
  .to_a

authors.map { |user| [user.id, user.association(:posts).size] }
```

See [doc/associations_loading.md](doc/associations_loading.md) for full preloading and join semantics.

## Immutable changes, persistence, and conflict handling

### Single-record writes and `#with`

`create!`, `update!`, and `delete!` live on the model class and return deeply frozen snapshots from `RETURNING *`.

- `record.with(...)` returns a new frozen snapshot without touching the original record or running SQL.
- `record.changes` reports net changes from the persisted baseline (`{ field => [old_value, new_value] }`), and `record.changed?` checks whether any (or a specific) attribute changed.
- `Model.update!(edited)` updates only the changed columns (plus `lock_version` when optimistic locking is enabled) and returns a clean snapshot with `changes == {}`.
- If subsequent `#with` edits revert every attribute back to its baseline value, `Model.update!(reverted)` runs zero SQL.
- `Model.update!(id, attrs)` patches by primary key directly; `Model.delete!(record_or_id)` deletes one row and returns a frozen unpersisted snapshot (`persisted? == false`).

```ruby
created = User.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")

edited = created.with(first_name: "Samuel").with(bio: "Editor")
created.first_name      # => "Sam"
edited.changed?(:bio)   # => true
edited.changes          # => { first_name: ["Sam", "Samuel"], bio: [nil, "Editor"] }

saved = User.update!(edited)
saved.changes           # => {}

# Reverting edits back to the baseline is a 0-SQL no-op:
reverted = saved.with(bio: "Temp").with(bio: "Editor")
User.update!(reverted)

# Key-based patch and delete:
patched = User.update!(saved.id, bio: "Senior Editor")
User.delete!(patched)
```

### Optimistic locking

Opt in per model with `optimistic_locking true` (uses `:lock_version`) or `optimistic_locking :version_column`. Updating or deleting a stale snapshot whose version no longer matches PostgreSQL raises `ValueRecord::StaleRecordError` while leaving the snapshot and its `#changes` intact:

```ruby
fresh = User.find(42)
User.update!(fresh.with(bio: "First update"))

begin
  User.update!(fresh.with(bio: "Stale update"))
rescue ValueRecord::StaleRecordError => error
  error.locking_column # => :lock_version
end
```

### Bulk writes

- `update_all` and `delete_all` require a `WHERE` filter by default. To intentionally affect every row in a table, pass `allow_unfiltered: true`. Relations with `joins`, `limit`, `offset`, `order`, `distinct`, `select`, `group`, or `having` raise `ArgumentError` with zero SQL.
- `insert_all` skips unique-constraint conflicts (`ON CONFLICT DO NOTHING`); `insert_all!` raises on conflict and rolls back multi-batch inserts.
- `upsert_all(rows, unique_by: ...)` updates writable columns on conflict with an explicit unique constraint or index, preserves `created_at`, and increments `lock_version` when present.
- `insert_all`, `insert_all!`, and `upsert_all` return a frozen `ValueRecord::BulkInsertResult` (`inserted_count` / `count`, `rows`, `empty?`).

```ruby
User.where(active: false).update_all(bio: "Archived")
User.where(active: false).delete_all

# Unfiltered bulk writes must opt in explicitly:
User.update_all({active: true}, allow_unfiltered: true)

User.insert_all(
  [
    {first_name: "Ada", last_name: "Lovelace", email: "ada@example.com"},
    {first_name: "Grace", last_name: "Hopper", email: "grace@example.com"}
  ],
  returning: :id
)

User.insert_all!(
  [{first_name: "Alan", last_name: "Turing", email: "alan@example.com"}],
  returning: :*
)

User.upsert_all(
  [{first_name: "Ada", last_name: "Byron", email: "ada@example.com"}],
  unique_by: :users_email_key,
  returning: :*
)
```

See [doc/examples/lifecycle.rb](doc/examples/lifecycle.rb) for a complete single-record write walkthrough.

## Transactions, savepoints, and snapshot semantics

`adapter.transaction` checks out one connection for the thread and shares it across all models using that adapter. Pass `isolation:` (`:read_committed`, `:repeatable_read`, or `:serializable`) on an outer transaction, raise `ValueRecord::Rollback` to roll back cleanly and return `nil`, and use `requires_new: true` inside a transaction for a PostgreSQL savepoint.

Returned `ValueRecord::Record` and `ValueRecord::BulkInsertResult` objects are immutable snapshots of each statement's result. Rolling back a transaction or savepoint never mutates or invalidates an already-returned Ruby value, and ValueRecord never retries transaction blocks implicitly.

```ruby
adapter.transaction do
  saved = User.create!(first_name: "Ada", last_name: "Lovelace", email: "ada@example.com")

  begin
    adapter.transaction(requires_new: true) do
      User.update!(saved.with(bio: "Inside savepoint"))
      raise ValueRecord::Rollback
    end
  rescue ValueRecord::StatementError
    nil
  end

  saved
end
```

See [doc/transactions_and_snapshots.md](doc/transactions_and_snapshots.md) for joined-transaction rollback rules and connection cleanup details.

## Query instrumentation

Query instrumentation is opt-in and carries zero overhead when no subscribers are attached. Use `adapter.capture_queries` or `adapter.count_queries` to inspect executed statements. Each `ValueRecord::QueryEvent` records `category`, `sql`, `bind_count`, `duration_ms`, `affected_rows`, `schema`, `error_class`, `sqlstate`, and `constraint_name`, and never leaks bind values.

```ruby
capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
  User.active.order(:id).to_a
end

capture.result
capture.application_events.map(&:sql)
capture.schema_events.size
capture.transaction_events.size

adapter.count_queries { User.find(42) }
```

## Intentional differences from Active Record

ValueRecord matches Active Record 8.1.4.1 behavior across supported query methods while making explicit departures for immutability, safety, and zero hidden I/O. The full 129-case comparison lives in [doc/compatibility_audit.md](doc/compatibility_audit.md), and allocation/latency measurements live in [doc/benchmarks.md](doc/benchmarks.md).

| Area | ValueRecord behavior | Active Record behavior |
| --- | --- | --- |
| Record mutability | Frozen `Data`-like value snapshots; class-level `create!`, `update!`, `delete!`; no instance `save`/`destroy`/`reload` | Mutable objects with instance persistence methods |
| Lifecycle hooks and scopes | No callbacks, model validations, `default_scope`, or ambient `current_scope` | Callbacks, validations, and `default_scope` |
| Association reads | `record.association(:name)` raises `AssociationNotLoadedError` with 0 SQL until preloaded | Lazy-loads via SQL on attribute access |
| `includes` filtering | Filtering an included table requires explicit `.joins` or `.left_joins` (`ArgumentError`, 0 SQL); no `references` | Infers `LEFT OUTER JOIN` via `references` or string heuristics |
| Partial `select` | Returns deeply frozen `ValueRecord::Projection` omitting unrequested columns; cannot be passed to `update!` | Returns a partial model with missing attributes or `nil` `id` |
| Raw SQL fragments | Rejected in `where`, `select`, `order` with `ArgumentError` and 0 SQL; use `ValueRecord::SqlExpression` | Executes raw SQL strings directly |
| Bounded aggregates | Applies `order`/`limit` inside a subquery before `sum`/`minimum`/`maximum`/`average` | Limits the outer aggregate result |
| Keyset batching | `find_each` / `find_in_batches` reject existing `order` or `offset` with `ArgumentError` and 0 SQL | Replaces existing order with primary-key order |
| Bulk writes | Unfiltered `update_all`/`delete_all` require `allow_unfiltered: true`; rejects joins/limit/order/select/group/having | Allows unfiltered bulk writes and silently drops or rewrites clauses |
| Transactions and snapshots | Immutable statement snapshots survive rollback unchanged; no implicit retries | Mutates in-memory state on rollback callbacks |

## Benchmarks

Steady-state medians measured on Ruby `3.4.13` against PostgreSQL `17.12` (`TRIALS=5`, `ActiveRecord 8.1.4.1` in an isolated subprocess, standard library timers and `GC.stat`/`ObjectSpace` only):

| Workload | `ValueRecord 0.1.0` | `ActiveRecord 8.1.4.1` | `::Data` baseline |
| --- | ---: | ---: | ---: |
| Non-`Object` public instance methods (10-col `User`) | 22 (0 forbidden) | 522 | 15 |
| Shallow record instance size | 80 B | 320 B | 160 B |
| Cold schema queries (read + 3-table preload) | 3 (1 + 2) | 16 (12 + 4) | n/a |
| Hot attribute reader (`id` + `first_name`, 10k ops) | 0.990 ms (10.10M ops/s, 0 allocs) | 2.818 ms (3.55M ops/s, 0 allocs) | 0.262 ms (38.1M ops/s, 0 allocs) |
| In-memory `Model.new` (1,000 ops, 0 SQL) | 3.702 ms (4 allocs/obj) | 9.697 ms (24 allocs/obj) | 0.528 ms (2 allocs/obj) |
| Single-row `User.find(id)` (100 ops, 100 queries) | 4.225 ms (42.3 us/op) | 10.762 ms (107.6 us/op) | n/a |
| Single-row `User.first` / `User.take` (100 ops) | 4.493 ms / 4.041 ms | 17.665 ms / 17.098 ms | n/a |
| Lazy scope chain (1,000 ops, 0 SQL) | 21.267 ms (35 allocs/op) | 28.513 ms (76 allocs/op) | n/a |
| Warm `pluck(:id, :email)` (200 rows, 1 query) | 0.595 ms (176.4 B/row) | 0.998 ms (296.4 B/row) | n/a |
| Warm full-record read (200 rows, 1 query) | 0.803 ms (8.3 allocs/row, 1,030 B/row) | 1.387 ms (13.6 allocs/row, 1,579 B/row) | 0.085 ms (2.0 allocs/row) |
| Warm full-record read (1,000 rows, 1 query) | 3.063 ms (8.1 allocs/row, 1,033 B/row) | 3.654 ms (13.1 allocs/row, 1,570 B/row) | n/a |
| Keyset batching (`find_in_batches`, 200 rows, batch 50) | 1.358 ms (4 queries, 50 peak live) | 3.075 ms (5 queries, 100 peak live) | n/a |
| Preloaded graph (`includes(:company, :posts)`, 200 users + 600 posts) | 4.527 ms (3 queries, 3,964 B/user) | 9.712 ms (3 queries, 6,789 B/user) | n/a |
| Single-row `create!` (50 ops, 50 queries) | 4.149 ms (12,050 ops/s, 69 allocs/op) | 17.615 ms (2,839 ops/s, 168 allocs/op) | n/a |
| Single-row `update!` (50 ops, 50 queries) | 4.096 ms (12,207 ops/s, 47 allocs/op) | 17.402 ms (2,873 ops/s, 151 allocs/op) | n/a |
| Single-row `delete!` / `destroy!` / `delete` (50 ops) | 9.861 ms (`delete!`, 32 allocs/op) | 15.039 ms (`destroy!`) / 15.815 ms (`delete`) | n/a |
| Bulk `insert_all!` (100 rows, 1 query) | 1.933 ms (51,723 rows/s) | 4.594 ms (21,766 rows/s) | n/a |

Using single-pass `PG::Result` hydration with lazy per-result C decoders, precompiled schema casters, direct PostgreSQL write compilation, fused placeholder collection, lock-free metadata caches, canonical point-lookup templates, and bounded per-connection prepared statements, `ValueRecord` beats `ActiveRecord 8.1.4.1` across every read, preload, point lookup, lazy relation chain, instantiation, hot attribute read, keyset batch, and single/bulk write workload while eagerly decoding and deeply freezing every snapshot with zero hidden mutation or lazy queries.

Reproduce against a disposable PostgreSQL database:

```bash
TMPDB="value_record_test_bench"
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@3.4.13 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT
VALUE_RECORD_TEST_DB="$TMPDB" TRIALS=5 mise x ruby@3.4.13 -- bundle exec ruby -Ilib -Ispec benchmarks/record_benchmark.rb
```

See [doc/benchmarks.md](doc/benchmarks.md) for full `min / median / max` tables, methodology, `#with` chains, keyset batching, transactions, and verified invariants.

## Lines of code comparison

Measured across Ruby source files in `lib/**/*.rb` on Ruby `3.4.13` (`ValueRecord 0.1.0` vs `ActiveRecord 8.1.4.1` and `pg 1.7.1` from `gemfiles/reference.gemfile.lock`). SLOC counts non-blank, non-comment lines (excluding `#` comment lines and `=begin`/`=end` blocks); C extension sources are excluded from both sides. Test-support code shipped inside `lib/` (fixtures, test helpers, lint modules) and test-harness runtime gems (`minitest`, `prism`, `drb`) are broken out from non-test runtime code.

### Library vs library

| Library | Non-test files / SLOC (total) | Test-support files / SLOC (total) | Combined `lib/` SLOC (total) | Relative non-test SLOC |
| --- | ---: | ---: | ---: | ---: |
| `ValueRecord 0.1.0` | 125 / 11,343 (14,314) | 0 / 0 (0) | 11,343 (14,314) | 1.0x |
| `ActiveRecord 8.1.4.1` | 387 / 39,504 (66,225) | 10 / 954 (1,833) | 40,458 (68,058) | 3.5x |

`ValueRecord`'s 11,343 SLOC comprises 8,200 SLOC of original code (60 files) and 3,143 SLOC of adapted Arel/`WhereClause`/`PredicateBuilder` files (65 files). Outside the shipped gem, the `ValueRecord` repository contains 22,042 SLOC of tests (66 files / 20,720 SLOC in `spec/` and 6 files / 1,322 SLOC in `reference/`) plus 2,356 SLOC in `benchmarks/`. `ActiveRecord`'s 10 test-support files in `lib/` are `fixtures.rb`, `fixture_set/*.rb`, `encryption/encrypted_fixtures.rb`, `test_databases.rb`, `test_fixtures.rb`, and `testing/query_assertions.rb`; its non-test code also ships multi-database adapters (PostgreSQL, MySQL/Trilogy, SQLite3), schema migrations, callbacks, validations, and Railties integration.

### Full PostgreSQL runtime dependency tree

Transitive runtime gem closure required to query PostgreSQL (`value_record` + `bigdecimal` + `pg` vs `activerecord` + `pg` + all transitive runtime dependencies, excluding test-only Gemfile entries such as `rspec`):

| Runtime stack | Non-test gems / files / SLOC (total) | Test-support & harness files / SLOC (total) | Combined SLOC (total) | Relative non-test SLOC |
| --- | ---: | ---: | ---: | ---: |
| `ValueRecord 0.1.0` + runtime deps | 3 / 159 / 14,028 (19,259) | 0 / 0 (0) | 14,028 (19,259) | 1.0x |
| `ActiveRecord 8.1.4.1` + `pg` + runtime deps | 15 / 1,003 / 79,419 (146,364) | 116 / 43,507 (82,271) | 122,926 (228,635) | 5.7x |

- **`ValueRecord` non-test runtime tree (3 gems, 14,028 SLOC):** `value_record 0.1.0` (11,343 SLOC), `pg 1.7.1` (1,427), `bigdecimal 4.1.3` (1,258).
- **`ActiveRecord` + `pg` non-test runtime tree (15 gems, 79,419 SLOC):** `activerecord 8.1.4.1` (39,504 SLOC), `activesupport 8.1.4.1` (15,261), `concurrent-ruby 1.3.8` (7,749), `activemodel 8.1.4.1` (3,941), `i18n 1.15.2` (3,138), `tzinfo 2.0.6` (2,700), `uri 1.1.2` (2,228), `pg 1.7.1` (1,427), `bigdecimal 4.1.3` (1,258), `json 3.3.0` (1,198), `logger 1.7.0` (482), `connection_pool 3.0.3` (293), `timeout 0.6.1` (168), `securerandom 0.4.1` (41), `base64 0.3.0` (31).
- **Test-support & test-harness code in `ActiveRecord`'s runtime tree (43,507 SLOC):** 3 runtime test-harness gems pulled in by `activesupport` (`prism 2.3.0` 36,771 SLOC, `minitest 6.1.0` 2,656, `drb 2.2.3` 1,675 — 77 files / 41,102 SLOC) plus 39 test/fixture/lint files inside `activesupport` (28 files / 1,401 SLOC), `activerecord` (10 files / 954 SLOC), and `activemodel` (1 file / 50 SLOC). Including test code, the combined runtime tree is 122,926 SLOC (**8.8x** `ValueRecord`).

## Runnable examples

All examples run against a disposable PostgreSQL database and verify zero Rails, Active Record, Active Model, Active Support, or Sequel code is loaded:

- [doc/examples/readme_walkthrough.rb](doc/examples/readme_walkthrough.rb): end-to-end walkthrough of the README API (snapshots, chained `#with`, 0-SQL revert, `Projection`, `includes`, `AssociationNotLoadedError`, joins/aggregates, optimistic locking, transaction rollback/savepoints, and bulk writes).
- [doc/examples/lifecycle.rb](doc/examples/lifecycle.rb): single-record persistence lifecycle with per-step query accounting.
- [doc/examples/offline_preloaded_graph.rb](doc/examples/offline_preloaded_graph.rb): nested preloading, closing and detaching the adapter, offline graph traversal, and reconnecting for parent-only updates.

Run the README walkthrough against a dedicated test database:

```bash
VALUE_RECORD_TEST_DB=value_record_test bundle exec ruby -Ilib -Ispec doc/examples/readme_walkthrough.rb
```

## Upstream attribution and selective updates

ValueRecord adapts selected SQL AST, PostgreSQL visitor, collector, `WhereClause`, and `PredicateBuilder` files from Ruby on Rails `v8.1.4.1` (MIT license). Attribution and upstream license text ship inside the gem in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) alongside ValueRecord's MIT [LICENSE.txt](LICENSE.txt).

ValueRecord does not run automatic Rails synchronization. Future upstream fixes are reviewed and ported manually in plain Ruby using the source map in [doc/upstream_sources.md](doc/upstream_sources.md) and the process in [doc/upstream_update_playbook.md](doc/upstream_update_playbook.md).
