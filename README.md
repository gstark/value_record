# ValueRecord

ValueRecord is a Ruby library for PostgreSQL that pairs Active Record-style query composition with immutable Ruby value objects. Queries read from PostgreSQL, persistence lives on model classes, associations load only when explicitly requested, and reading any attribute or association on a returned value never issues SQL.

Runtime dependencies are `pg` (`>= 1.5, < 2.0`) and `bigdecimal`. ValueRecord has no runtime dependency on Rails, Active Record, Active Model, Active Support, or Sequel.

## Design goals

- **Immutable snapshots.** Every returned `ValueRecord::Record` follows Ruby `Data` value semantics: frozen attributes, equality by class and values, `#with` for copy-on-write edits, and `#changes` tracking against the persisted baseline. Instances have no `save`, `update`, `destroy`, or `reload` methods.
- **Composable, lazy relations.** `ValueRecord::Relation` objects are deeply frozen and reusable. Building a relation runs zero SQL until you materialize rows, read scalars, compute an aggregate, or execute a bulk write.
- **Explicit associations.** `preload` and `includes` load associations in batched queries and attach frozen values to each snapshot. Reading an unloaded association raises `ValueRecord::Associations::AssociationNotLoadedError` with zero SQL.
- **Explicit SQL and write boundaries.** Raw SQL strings are rejected in `where`, `select`, and `order` (`ArgumentError`, zero SQL); bound expressions use `ValueRecord::SqlExpression`. Unfiltered `update_all` and `delete_all` require `allow_unfiltered: true`.
- **No hidden lifecycle magic.** There are no persistence callbacks, model validations, `default_scope`, or implicit timestamp mutations.

## Installation and requirements

- **Ruby:** `>= 4.0` (CI tests Ruby 4.0)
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
# When you run DISCARD ALL or PG::Connection#reset on it, tell the adapter:
# adapter.session_reset!(pg_conn)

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

Raw SQL fragments passed to `where`, `select`, or `order` raise `ArgumentError` with zero SQL executed. Wrap trusted SQL fragments in `ValueRecord::SqlExpression` and pass all values as positional (`?`) or named (`:name`) binds:

```ruby
summary_expr = ValueRecord::SqlExpression.new("COALESCE(bio, ?) AS summary", "none")
User.select(:id, summary_expr).where(active: true).order(:id).to_a

User.where(
  ValueRecord::SqlExpression.new("LOWER(first_name) = :name", name: "sam")
).to_a
```

### Qualified columns and ordering expressions

`order`, `reorder`, `select`, `reselect`, `pluck`, `pick`, and `group` accept
`"table.column"`. Each part must be a plain identifier. Both parts are quoted.
A symbol still names one column. The table can be joined after the clause is built.
PostgreSQL reports a missing table. Qualified scalar reads use PostgreSQL codecs;
joined model enums and declared attribute types do not apply.

`order` also accepts a `ValueRecord::SqlExpression`. Its default direction is
ascending. Use `.asc` or `.desc` to specify the direction. `reverse_order` and
`last` reverse it. Values remain bound parameters.

```ruby
User.order("companies.name" => :desc)
  .joins(:company)
  .pluck("companies.name", "users.email")

priority = ValueRecord::SqlExpression.new("CASE WHEN first_name = ? THEN 0 ELSE 1 END", "Sam")
User.order(priority, :id).pluck(:email)
User.order(priority.desc, :id).first
```

### Implicit finder order

Set `implicit_order_column` to opt in to a finder order. The setting is inherited
and defaults to `nil`. A subclass can set it back to `nil`.
When there is no explicit order, `first`, `last`, their count forms, and
`reverse_order` use this column followed by the primary key. A model without a
primary key uses the column alone. `take`, `find`, `find_by`, `to_a`, and keyset
batches keep their existing behavior.

```ruby
User.implicit_order_column = :created_at
User.first(2)
User.last
User.implicit_order_column = nil
```

### PostgreSQL time of day

PostgreSQL `time` (`time without time zone`) and `time[]` decode automatically.
The codec returns frozen UTC `Time` values on 2000-01-01 with microseconds.
`24:00:00` returns 2000-01-02 midnight UTC and writes back as `24:00:00`.
Other `Time` and `DateTime` inputs use their wall-clock fields; the date and zone
are ignored. Strings accept `HH:MM`, `HH:MM:SS`, and fractional seconds.
Precision below a microsecond is truncated. `timetz` is unsupported.

```ruby
codec = ValueRecord::Types.default_registry.resolve!(:time)
codec.deserialize("09:30:00.123456") # => 2000-01-01 09:30:00.123456 UTC
codec.serialize(Time.new(2026, 1, 1, 9, 30, 0, "+05:30")) # => "09:30:00.000000"
codec.serialize(codec.deserialize("24:00:00")) # => "24:00:00"
```

### Custom codecs and frozen values

The library copies and freezes each value of a custom codec. A codec whose `cast` and `deserialize`
return deeply frozen values can define `returns_frozen_values?` as `true`. The library then keeps the
value without a copy, which matters for large JSON documents.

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

A `has_many` is in primary-key order. Declare another order with column names, and PostgreSQL sorts the rows with the collation of each column. The order applies to preloading only:

```ruby
has_many :posts, order: :title
has_many :comments, order: [:pinned, :created_at]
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

- `update_all` and `delete_all` require a `WHERE` filter by default. To intentionally affect every row in a table, pass `allow_unfiltered: true`. Relations with `joins`, `limit`, `offset`, `order`, `distinct`, `select`, `group`, `having`, or `lock` raise `ArgumentError` with zero SQL.
- `update_all` also takes a `ValueRecord::SqlExpression` as a value, such as `update_all(hits: ValueRecord::SqlExpression.new("hits + ?", 1))`. PostgreSQL computes it from the stored row, so two updates at once both count.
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

### Row locks

`Model.lock` and `relation.lock` add `FOR UPDATE`. Pass `false` or `nil` to remove
it. A string must match `FOR (UPDATE | NO KEY UPDATE | SHARE | KEY SHARE)` with
optional `OF name[, name...]` and optional `NOWAIT` or `SKIP LOCKED`. Names must
be plain identifiers. Keywords are case insensitive.

A lock lasts only until its transaction ends. The library does not require an
open transaction. All relation readers and keyset batches retain the lock.
With `preload` or `includes`, only the root query is locked. Locks cannot be
combined with `distinct`, `group`, `having`, aggregates, predicate subqueries,
`update_all`, or `delete_all`.

```ruby
adapter.transaction do
  user = User.lock("FOR UPDATE NOWAIT").find(42)
  User.update!(user.with(bio: "Reviewed"))
end
```

## Transactions, savepoints, and snapshot semantics

`adapter.transaction` checks out one connection for the fiber and shares it across all models using that adapter. Pass `isolation:` (`:read_committed`, `:repeatable_read`, or `:serializable`) on an outer transaction, raise `ValueRecord::Rollback` to roll back cleanly and return `nil`, and use `requires_new: true` inside a transaction for a PostgreSQL savepoint.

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

### After-commit blocks

`adapter.after_commit` requires a block and returns `nil`. It runs at once outside
a transaction. Inside a transaction, it runs after the outermost commit on this
adapter and fiber. A savepoint rollback discards its blocks. An outer rollback,
failed commit, or lost connection discards all blocks for that transaction.

Blocks run in registration order after transaction state is cleared and the
connection is returned to the pool. A block can open another transaction.
If a block raises, the remaining blocks still run and the first error is raised.
The database work stays committed. The transaction return value stays unchanged
when all blocks succeed. This is a transaction feature, not a persistence callback.

For a borrowed connection with an existing transaction, blocks run when ValueRecord
releases its outermost savepoint. The owner has not necessarily committed yet.

```ruby
completed = []
adapter.transaction do
  User.update!(42, bio: "Reviewed")
  adapter.after_commit { completed << :reviewed }
end
completed.first # => :reviewed
```

`adapter.after_rollback` requires a block and returns `nil`. The block runs when the
transaction or savepoint that holds it rolls back, or when one around it does.
Outside a transaction the block is dropped.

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

## Schema files and migrations

Load the migration API explicitly. This does not load Rake or open a connection.

```ruby
require "value_record/migrations"

ValueRecord::Migrations::Generator.generate("CreateProjects", path: "db/migrate")
```

### Write a migration

The generator creates a file such as `db/migrate/20260101000001_create_projects.rb`.
Use `execute` for PostgreSQL statements. Put the reverse operation in `down`.

```ruby
class CreateProjects < ValueRecord::Migrations::Migration
  def up
    execute("CREATE TABLE projects (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL)")
  end

  def down
    execute("DROP TABLE projects")
  end
end
```

Each migration runs in a transaction by default. PostgreSQL requires
`CREATE INDEX CONCURRENTLY` to run outside a transaction. Put it in a separate
migration with `disable_ddl_transaction!`.

```ruby
class IndexProjectsOnName < ValueRecord::Migrations::Migration
  disable_ddl_transaction!

  def up
    execute("CREATE INDEX CONCURRENTLY projects_name ON projects (name)")
  end

  def down
    execute("DROP INDEX CONCURRENTLY projects_name")
  end
end
```

A library can use the same PostgreSQL connection. For example, a migration
that uses DecentJob can apply a fixed schema version in `up`. A migration
without a `down` method cannot roll back.

```ruby
class InstallDecentJob < ValueRecord::Migrations::Migration
  def up
    DecentJob::Schema.apply(connection.raw_connection, through: 11)
  end
end
```

### Run migrations

Use an open adapter from your application. The migrator uses a PostgreSQL
advisory lock to serialize migration runs. It reads and writes the same
`schema_migrations` table as Active Record.

```ruby
migrator = ValueRecord::Migrations::Migrator.new(adapter, paths: "db/migrate", output: $stdout)
migrator.status.each { |entry| puts [entry.status, entry.version, entry.name].join(" ") }
migrator.migrate if migrator.pending?
migrator.check_pending!
```

- `migrate` applies pending files in numeric version order.
- `migrate(target: 20260101000001)` moves up or down to that version.
- `rollback(steps: 2)` reverts the last two applied versions.
- `check_pending!` raises `PendingMigrationError` if any files are pending.
  It raises `BaselineError` if the database is behind `baseline_version:`.

The migrator clears the adapter's default `ValueRecord::Schema::Cache` after
each migration and at the end of the run. Pass any additional caches in
`schema_caches:` to the migrator or to `Schema.load`.

### Set a baseline for an existing application

Recorded versions can have no matching file. The migrator cannot revert
those versions. If you remove old migrations, set `baseline_version:` to
the version that must already be present before new migrations run.

```ruby
ValueRecord::Migrations::Migrator.new(
  adapter, paths: "db/migrate", baseline_version: 20260101000001
).migrate
```

For a baseline that can build an empty database, put `baseline!` in the
migration class instead. It runs when there are no recorded versions.
It skips a recorded baseline and raises `BaselineError` if other versions
exist but the baseline is missing.

### Dump and load a schema

`Schema.dump` uses `pg_dump --schema-only`. It removes version banners,
owner and privilege statements, and top-level `psql` commands. It appends
the recorded migration versions in numeric order. Commit the normalized
`db/structure.sql` with your migrations.

```ruby
ValueRecord::Migrations::Schema.dump(adapter, path: "db/structure.sql")
```

Load the file into an empty database. The loader runs SQL directly through
`pg`, so production needs neither `psql` nor `pg_dump`. Only load trusted
SQL. You can also pass `sql:` in place of `path:`.

```ruby
ValueRecord::Migrations::Schema.load(empty_adapter, path: "db/structure.sql")
```

Register a dumper before the dump to include a library's version rows.
`dump_table_rows` qualifies the table name and returns `nil` for a missing
or empty table. Choose a unique sort key for stable output.

```ruby
ValueRecord::Migrations::Schema.register_dumper(:decent_job) do |db|
  ValueRecord::Migrations::Schema.dump_table_rows(db, "decent_job_schema_migrations", order_by: "version")
end
```

Registered dumpers run in name order. Pass `include_registered: false`
to skip them. Pass `extra_dumpers:` for additional callables that run
only for this dump. Each callable receives the adapter and returns SQL
or `nil`. Use schema-qualified names because `pg_dump` clears the search path.

### Create or drop a database

Use a PostgreSQL role with the required privileges. The server must have
the requested locale. For example, create a disposable database and drop
it after use.

```ruby
config = ValueRecord::Config.new(dbname: "projects_test")
ValueRecord::Migrations::Database.create(config, encoding: "UTF8", collation: "en_US.UTF-8")
# Close all connections to the disposable database before you drop it.
ValueRecord::Migrations::Database.drop(config)
```

### Install the Rake tasks

Add Rake to the application bundle. Put this opt-in setup in your Rakefile.
The callable reads the configuration when a task needs the database.

```ruby
require "value_record/migrations/tasks"

ValueRecord::Migrations::Tasks.install(
  config: -> { ENV.fetch("DATABASE_URL") },
  migrations_path: "db/migrate",
  schema_path: "db/structure.sql",
  dump_schema: false
)
```

- `db:create` and `db:drop` manage the database.
- `db:migration[CreateProjects]` generates a migration. You can also set `NAME`.
- `db:migrate` accepts an optional `VERSION`. Both `db:migrate:up` and `db:migrate:down` require it.
- `db:rollback` accepts `STEP` and defaults to one migration.
- `db:migrate:status` lists versions. `db:abort_if_pending_migrations` checks for pending files.
- `db:schema:dump` writes the schema. `db:schema:load` loads it.

Set `dump_schema: true` to dump after `db:migrate` and `db:rollback`.
The default lets both tasks run without `pg_dump`.

## Intentional differences from Active Record

ValueRecord matches Active Record 8.1.4.1 behavior across supported query methods while making explicit departures for immutability, safety, and zero hidden I/O. The full 129-case comparison lives in [doc/compatibility_audit.md](doc/compatibility_audit.md), and full benchmark methodology lives in [doc/benchmarks.md](doc/benchmarks.md).

<table>
  <thead>
    <tr>
      <th align="left">Area</th>
      <th align="left">ValueRecord</th>
      <th align="left">Active Record</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td colspan="3"><b>Records and lifecycle</b></td>
    </tr>
    <tr>
      <td><b>Record mutability</b></td>
      <td><b>Frozen value snapshots</b><br><sub>Class-level <code>create!</code>, <code>update!</code>, <code>delete!</code>; no instance <code>save</code>, <code>destroy</code>, or <code>reload</code></sub></td>
      <td>Mutable model objects<br><sub>Instance persistence and mutation methods</sub></td>
    </tr>
    <tr>
      <td><b>Hooks and scopes</b></td>
      <td><b>None</b><br><sub>No callbacks, model validations, <code>default_scope</code>, or ambient <code>current_scope</code></sub></td>
      <td>Lifecycle hooks and defaults<br><sub>Callbacks, validations, and <code>default_scope</code></sub></td>
    </tr>
    <tr>
      <td><b>Partial <code>select</code></b></td>
      <td><b>Frozen <code>ValueRecord::Projection</code></b><br><sub>Omits unrequested columns; rejected by <code>update!</code></sub></td>
      <td>Partial model instance<br><sub>Missing attributes or <code>nil</code> <code>id</code></sub></td>
    </tr>
    <tr>
      <td colspan="3"><b>Queries and associations</b></td>
    </tr>
    <tr>
      <td><b>Association reads</b></td>
      <td><b>Explicit preload required</b><br><sub><code>association(:name)</code> raises <code>AssociationNotLoadedError</code> (0 SQL) until loaded</sub></td>
      <td>Implicit lazy loading<br><sub>Issues SQL on attribute access</sub></td>
    </tr>
    <tr>
      <td><b><code>includes</code> filtering</b></td>
      <td><b>Explicit <code>.joins</code> or <code>.left_joins</code></b><br><sub>Raises <code>ArgumentError</code> (0 SQL) otherwise; no <code>references</code></sub></td>
      <td>Implicit join inference<br><sub>Infers <code>LEFT OUTER JOIN</code> via <code>references</code> or heuristics</sub></td>
    </tr>
    <tr>
      <td><b>Raw SQL fragments</b></td>
      <td><b>Rejected in query clauses</b><br><sub>Raises <code>ArgumentError</code> (0 SQL); use <code>ValueRecord::SqlExpression</code></sub></td>
      <td>Accepted directly<br><sub>Executes raw SQL strings in <code>where</code>, <code>select</code>, <code>order</code></sub></td>
    </tr>
    <tr>
      <td><b>Bounded aggregates</b></td>
      <td><b>Subquery before aggregate</b><br><sub>Applies <code>order</code>/<code>limit</code> inside a subquery for <code>sum</code>, <code>minimum</code>, <code>maximum</code>, <code>average</code></sub></td>
      <td>Outer limit<br><sub>Limits the outer aggregate result</sub></td>
    </tr>
    <tr>
      <td><b>Keyset batching</b></td>
      <td><b>Strict cursor ownership</b><br><sub><code>find_each</code> / <code>find_in_batches</code> reject existing <code>order</code> or <code>offset</code> (0 SQL)</sub></td>
      <td>Rewrites ordering<br><sub>Replaces existing order with primary-key order</sub></td>
    </tr>
    <tr>
      <td colspan="3"><b>Writes and transactions</b></td>
    </tr>
    <tr>
      <td><b>Bulk writes</b></td>
      <td><b>Guarded by default</b><br><sub>Unfiltered <code>update_all</code>/<code>delete_all</code> need <code>allow_unfiltered: true</code>; rejects joins/limit/order/select/group/having</sub></td>
      <td>Permissive bulk writes<br><sub>Allows unfiltered writes and drops or rewrites clauses</sub></td>
    </tr>
    <tr>
      <td><b>Rollback semantics</b></td>
      <td><b>Snapshots stay immutable</b><br><sub>Returned values survive rollback unchanged; no implicit retries</sub></td>
      <td>Rollback callbacks<br><sub>Mutates in-memory state after rollback</sub></td>
    </tr>
  </tbody>
</table>

## Benchmarks

Steady-state medians measured on Ruby `3.4.13` against PostgreSQL `17.12` (`TRIALS=5`, `ActiveRecord 8.1.4.1` in an isolated subprocess, standard library timers and `GC.stat`/`ObjectSpace` only):

<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="doc/assets/benchmarks-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="doc/assets/benchmarks-light.svg">
    <img alt="Median latency benchmarks: ValueRecord 0.1.0 vs ActiveRecord 8.1.4.1" src="doc/assets/benchmarks-light.svg" width="860">
  </picture>
</p>

### Object footprint and in-memory operations

<table>
  <thead>
    <tr>
      <th align="left">Metric</th>
      <th align="right">ValueRecord&nbsp;0.1.0</th>
      <th align="right">ActiveRecord&nbsp;8.1.4.1</th>
      <th align="right">::Data&nbsp;baseline</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><b>Public instance methods</b><br><sub>10-column <code>User</code>, excluding <code>Object</code></sub></td>
      <td align="right"><b>22</b><br><sub>0 persistence methods</sub></td>
      <td align="right">522<br><sub>23.7x more methods</sub></td>
      <td align="right">15<br><sub>base value type</sub></td>
    </tr>
    <tr>
      <td><b>Shallow instance size</b><br><sub>Single hydrated record</sub></td>
      <td align="right"><b>80&nbsp;B</b><br><sub>4.0x smaller than AR</sub></td>
      <td align="right">320&nbsp;B<br><sub>4.0x larger</sub></td>
      <td align="right">160&nbsp;B<br><sub>2.0x larger</sub></td>
    </tr>
    <tr>
      <td><b>Hot attribute reader</b><br><sub><code>id</code> + <code>first_name</code>, 10k ops, 0 SQL</sub></td>
      <td align="right"><b>0.99&nbsp;ms</b><br><sub>10.10M ops/s, 0 allocs</sub></td>
      <td align="right">2.82&nbsp;ms<br><sub>3.55M ops/s, 0 allocs</sub></td>
      <td align="right">0.26&nbsp;ms<br><sub>38.1M ops/s, 0 allocs</sub></td>
    </tr>
    <tr>
      <td><b>In-memory <code>Model.new</code></b><br><sub>1,000 objects, 0 SQL</sub></td>
      <td align="right"><b>3.70&nbsp;ms</b><br><sub>4 allocs/obj</sub></td>
      <td align="right">9.70&nbsp;ms<br><sub>24 allocs/obj</sub></td>
      <td align="right">0.53&nbsp;ms<br><sub>2 allocs/obj</sub></td>
    </tr>
  </tbody>
</table>

### PostgreSQL reads, preloading, lookups, and writes

<table>
  <thead>
    <tr>
      <th align="left">Workload</th>
      <th align="right">ValueRecord&nbsp;0.1.0</th>
      <th align="right">ActiveRecord&nbsp;8.1.4.1</th>
      <th align="right">vs&nbsp;AR</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td colspan="4"><b>Reads, batching, and preloading</b></td>
    </tr>
    <tr>
      <td><b>Cold schema queries</b><br><sub>Initial read + 3-table preload</sub></td>
      <td align="right"><b>3&nbsp;queries</b><br><sub>1 read, 2 preload</sub></td>
      <td align="right">16&nbsp;queries<br><sub>12 read, 4 preload</sub></td>
      <td align="right"><b>5.3x</b><br><sub>fewer</sub></td>
    </tr>
    <tr>
      <td><b>Warm <code>pluck(:id, :email)</code></b><br><sub>200 rows, 1 query</sub></td>
      <td align="right"><b>0.60&nbsp;ms</b><br><sub>176 B/row</sub></td>
      <td align="right">1.00&nbsp;ms<br><sub>296 B/row</sub></td>
      <td align="right"><b>1.7x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Warm full-record read (200 rows)</b><br><sub>1 query, 10 columns eagerly decoded</sub></td>
      <td align="right"><b>0.80&nbsp;ms</b><br><sub>8.3 allocs/row, 1,030 B/row</sub></td>
      <td align="right">1.39&nbsp;ms<br><sub>13.6 allocs/row, 1,579 B/row</sub></td>
      <td align="right"><b>1.7x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Warm full-record read (1,000 rows)</b><br><sub>1 query, 10 columns eagerly decoded</sub></td>
      <td align="right"><b>3.06&nbsp;ms</b><br><sub>8.1 allocs/row, 1,033 B/row</sub></td>
      <td align="right">3.65&nbsp;ms<br><sub>13.1 allocs/row, 1,570 B/row</sub></td>
      <td align="right"><b>1.2x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Keyset <code>find_in_batches</code></b><br><sub>200 rows, batch size 50</sub></td>
      <td align="right"><b>1.36&nbsp;ms</b><br><sub>4 queries, 50 peak live</sub></td>
      <td align="right">3.08&nbsp;ms<br><sub>5 queries, 100 peak live</sub></td>
      <td align="right"><b>2.3x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Preload <code>includes(:company, :posts)</code></b><br><sub>200 users + 600 posts, 3 queries</sub></td>
      <td align="right"><b>4.53&nbsp;ms</b><br><sub>39 allocs/user, 3,964 B/user</sub></td>
      <td align="right">9.71&nbsp;ms<br><sub>83 allocs/user, 6,789 B/user</sub></td>
      <td align="right"><b>2.1x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td colspan="4"><b>Point lookups and lazy chaining</b></td>
    </tr>
    <tr>
      <td><b><code>User.find(id)</code></b><br><sub>100 ops, 100 queries</sub></td>
      <td align="right"><b>4.23&nbsp;ms</b><br><sub>42.3 us/op, 18 allocs</sub></td>
      <td align="right">10.76&nbsp;ms<br><sub>107.6 us/op, 58 allocs</sub></td>
      <td align="right"><b>2.5x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b><code>User.first</code> / <code>User.take</code></b><br><sub>100 ops, 100 queries</sub></td>
      <td align="right"><b>4.49&nbsp;/&nbsp;4.04&nbsp;ms</b><br><sub>11 allocs/op</sub></td>
      <td align="right">17.67&nbsp;/&nbsp;17.10&nbsp;ms<br><sub>128 / 89 allocs/op</sub></td>
      <td align="right"><b>3.9x&nbsp;/&nbsp;4.2x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Lazy scope chain</b><br><sub>1,000 chains, 0 SQL</sub></td>
      <td align="right"><b>21.27&nbsp;ms</b><br><sub>35 allocs/op</sub></td>
      <td align="right">28.51&nbsp;ms<br><sub>76 allocs/op</sub></td>
      <td align="right"><b>1.3x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td colspan="4"><b>Single-row and bulk writes</b></td>
    </tr>
    <tr>
      <td><b>Single-row <code>create!</code></b><br><sub>50 ops, <code>RETURNING *</code></sub></td>
      <td align="right"><b>4.15&nbsp;ms</b><br><sub>12,050 ops/s, 69 allocs/op</sub></td>
      <td align="right">17.62&nbsp;ms<br><sub>2,839 ops/s, 168 allocs/op</sub></td>
      <td align="right"><b>4.2x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Single-row <code>update!</code></b><br><sub>50 ops, <code>RETURNING *</code></sub></td>
      <td align="right"><b>4.10&nbsp;ms</b><br><sub>12,207 ops/s, 47 allocs/op</sub></td>
      <td align="right">17.40&nbsp;ms<br><sub>2,873 ops/s, 151 allocs/op</sub></td>
      <td align="right"><b>4.2x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Single-row <code>delete!</code> vs <code>destroy!</code> / <code>delete</code></b><br><sub>50 ops, <code>RETURNING *</code></sub></td>
      <td align="right"><b>9.86&nbsp;ms</b><br><sub>32 allocs/op</sub></td>
      <td align="right">15.04&nbsp;/&nbsp;15.82&nbsp;ms<br><sub>57 allocs/op</sub></td>
      <td align="right"><b>1.5x&nbsp;/&nbsp;1.6x</b><br><sub>faster</sub></td>
    </tr>
    <tr>
      <td><b>Bulk <code>insert_all!</code></b><br><sub>100 rows, 1 query</sub></td>
      <td align="right"><b>1.93&nbsp;ms</b><br><sub>51,723 rows/s</sub></td>
      <td align="right">4.59&nbsp;ms<br><sub>21,766 rows/s</sub></td>
      <td align="right"><b>2.4x</b><br><sub>faster</sub></td>
    </tr>
  </tbody>
</table>

Using single-pass `PG::Result` hydration with lazy per-result C decoders, precompiled schema casters, direct PostgreSQL write compilation, fused placeholder collection, lock-free metadata caches, canonical point-lookup templates, and bounded per-connection prepared statements, `ValueRecord` beats `ActiveRecord 8.1.4.1` across every read, preload, point lookup, lazy relation chain, instantiation, hot attribute read, keyset batch, and single/bulk write workload while eagerly decoding and deeply freezing every snapshot with zero hidden mutation or lazy queries.

<details>
<summary>Reproduce benchmarks locally</summary>

```bash
TMPDB="value_record_test_bench"
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@4.0.10 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT
VALUE_RECORD_TEST_DB="$TMPDB" TRIALS=5 mise x ruby@4.0.10 -- bundle exec ruby -Ilib -Ispec benchmarks/record_benchmark.rb
```

</details>

See [doc/benchmarks.md](doc/benchmarks.md) for full `min / median / max` tables, methodology, `#with` chains, keyset batching, transactions, and verified invariants.

## Lines of code comparison

Measured across Ruby source files in `lib/**/*.rb` on Ruby `3.4.13` (`ValueRecord 0.1.0` vs `ActiveRecord 8.1.4.1` and `pg 1.7.1` from `gemfiles/reference.gemfile.lock`). SLOC counts non-blank, non-comment Ruby lines (excluding C extensions). Test-support code shipped inside `lib/` and test-harness runtime gems (`prism`, `minitest`, `drb`) are separated from non-test runtime code.

<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="doc/assets/loc-comparison-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="doc/assets/loc-comparison-light.svg">
    <img alt="Lines of code comparison: ValueRecord 0.1.0 vs ActiveRecord 8.1.4.1" src="doc/assets/loc-comparison-light.svg" width="860">
  </picture>
</p>

<table>
  <thead>
    <tr>
      <th align="left">Stack</th>
      <th align="right">Files</th>
      <th align="right">Non-test&nbsp;SLOC</th>
      <th align="right">Test&nbsp;SLOC</th>
      <th align="right">Ratio</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td colspan="5"><b>Library vs library (<code>lib/**/*.rb</code>)</b></td>
    </tr>
    <tr>
      <td><b>ValueRecord 0.1.0</b><br><sub>60 original, 65 adapted</sub></td>
      <td align="right"><b>125</b><br><sub>non-test</sub></td>
      <td align="right"><b>11,343</b><br><sub>14,314&nbsp;total</sub></td>
      <td align="right"><b>0</b><br><sub>0&nbsp;files</sub></td>
      <td align="right"><b>1.0x</b><br><sub>baseline</sub></td>
    </tr>
    <tr>
      <td>ActiveRecord 8.1.4.1<br><sub>Multi-DB, migrations, callbacks, Railties</sub></td>
      <td align="right">397<br><sub>387&nbsp;+&nbsp;10&nbsp;test</sub></td>
      <td align="right">39,504<br><sub>66,225&nbsp;total</sub></td>
      <td align="right">954<br><sub>1,833&nbsp;total</sub></td>
      <td align="right">3.5x<br><sub>non-test</sub></td>
    </tr>
    <tr>
      <td colspan="5"><b>Full PostgreSQL runtime dependency tree</b></td>
    </tr>
    <tr>
      <td><b>ValueRecord + deps</b> <sub>(3&nbsp;gems)</sub><br><sub><code>value_record</code>, <code>pg</code>, <code>bigdecimal</code></sub></td>
      <td align="right"><b>159</b><br><sub>non-test</sub></td>
      <td align="right"><b>14,028</b><br><sub>19,259&nbsp;total</sub></td>
      <td align="right"><b>0</b><br><sub>0&nbsp;files</sub></td>
      <td align="right"><b>1.0x</b><br><sub>baseline</sub></td>
    </tr>
    <tr>
      <td>ActiveRecord + deps <sub>(18&nbsp;gems)</sub><br><sub>15 runtime + 3 test-harness gems</sub></td>
      <td align="right">1,119<br><sub>1,003&nbsp;+&nbsp;116&nbsp;test</sub></td>
      <td align="right">79,419<br><sub>146,364&nbsp;total</sub></td>
      <td align="right">43,507<br><sub>82,271&nbsp;total</sub></td>
      <td align="right">5.7x&nbsp;/&nbsp;8.8x<br><sub>non-test&nbsp;/&nbsp;all</sub></td>
    </tr>
  </tbody>
</table>

<details>
<summary>Per-gem SLOC breakdown and repository test counts</summary>

- **`ValueRecord` library breakdown (11,343 SLOC):** 8,200 SLOC of original code (60 files) and 3,143 SLOC of adapted Arel/`WhereClause`/`PredicateBuilder` files (65 files). Outside the shipped gem, the repository holds 22,042 SLOC of tests (66 files / 20,720 SLOC in `spec/`, 6 files / 1,322 SLOC in `reference/`) and 2,356 SLOC in `benchmarks/`.
- **`ValueRecord` non-test runtime tree (3 gems, 14,028 SLOC):** `value_record 0.1.0` (11,343), `pg 1.7.1` (1,427), `bigdecimal 4.1.3` (1,258).
- **`ActiveRecord` + `pg` non-test runtime tree (15 gems, 79,419 SLOC):** `activerecord 8.1.4.1` (39,504), `activesupport 8.1.4.1` (15,261), `concurrent-ruby 1.3.8` (7,749), `activemodel 8.1.4.1` (3,941), `i18n 1.15.2` (3,138), `tzinfo 2.0.6` (2,700), `uri 1.1.2` (2,228), `pg 1.7.1` (1,427), `bigdecimal 4.1.3` (1,258), `json 3.3.0` (1,198), `logger 1.7.0` (482), `connection_pool 3.0.3` (293), `timeout 0.6.1` (168), `securerandom 0.4.1` (41), `base64 0.3.0` (31).
- **Test-support and test-harness code in `ActiveRecord`'s runtime tree (43,507 SLOC):** 3 runtime test-harness gems pulled in by `activesupport` (`prism 2.3.0` 36,771 SLOC, `minitest 6.1.0` 2,656, `drb 2.2.3` 1,675 — 77 files / 41,102 SLOC) plus 39 test/fixture/lint files inside `activesupport` (28 files / 1,401 SLOC), `activerecord` (10 files / 954 SLOC: `fixtures.rb`, `fixture_set/*.rb`, `encryption/encrypted_fixtures.rb`, `test_databases.rb`, `test_fixtures.rb`, `testing/query_assertions.rb`), and `activemodel` (1 file / 50 SLOC). Combined runtime tree: 122,926 SLOC (**8.8x** `ValueRecord`).

</details>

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
