# First public API specification

This document specifies the first public slice of ValueRecord. Every example below has a matching executable check in `doc/examples/first_public_api.rb`.

Run the executable contract directly with pure Ruby:

```bash
mise x ruby@4.0.10 -- ruby doc/examples/first_public_api.rb
```

## Scope

The first slice targets a narrow vertical path so the value model and query contract stay concrete:

- PostgreSQL only, using the `pg` driver directly.
- Single-column primary key, defaulting to `id`.
- One table (`users`).
- Zero Rails runtime dependencies. ValueRecord never requires `rails`, `activerecord`, `activemodel`, `activesupport`, or `sequel`.
- Zero implicit I/O. Requiring the library or defining a model opens no database connection and runs 0 queries. Reading any attribute or plain Ruby method on a returned record runs 0 queries.

## Model and scopes

Models subclass `ValueRecord::Record`. Scopes declare named query fragments, and instance methods are ordinary Ruby methods operating on frozen attribute values.

```ruby
class User < ValueRecord::Record
  scope :active, -> { where(active: true) }

  def full_name
    "#{first_name} #{last_name}"
  end
end
```

By convention, `User` maps to the `users` table with primary key `id`.

Records follow Ruby `Data` semantics:

- Every returned `User` is frozen (`user.frozen? == true`).
- Equality (`==`, `eql?`, `hash`) compares class and attribute values.
- Persistence methods live on the class (`User.update!`), not on instances.
- Instances do not respond to `save`, `reload`, or `destroy`.
- Classes do not provide lifecycle callbacks (`before_save`, `after_save`) or `default_scope`. Filters like `active` apply only when a caller asks for them.

## Method contracts

The table below defines SQL timing, return types, and no-match behavior for every method in the first slice.

| Method | SQL queries | Return value and class | No-match or error behavior |
| --- | --- | --- | --- |
| `User.find(id)` | 1 `SELECT ... LIMIT 1` immediately | Frozen `User` with `changes == {}` | Raises `ValueRecord::RecordNotFound` |
| `User.active` | 0 (lazy) | Frozen `ValueRecord::Relation` | Does not execute SQL |
| `relation.where(**conditions)` | 0 (lazy) | New frozen `ValueRecord::Relation` (or frozen chain proxy when called with no args) | Does not execute SQL |
| `relation.where.not(**conditions)` | 0 (lazy) | New frozen `ValueRecord::Relation` | Does not execute SQL |
| `relation.order(**spec)` | 0 (lazy) | New frozen `ValueRecord::Relation` | Raises `ArgumentError` on invalid direction; does not execute SQL |
| `relation.first!` | 1 `SELECT ... LIMIT 1` | Frozen `User` with `changes == {}` | Raises `ValueRecord::RecordNotFound` |
| `relation.first` | 1 `SELECT ... LIMIT 1` | Frozen `User` with `changes == {}`, or `nil` (`NilClass`) | Returns `nil` |
| `user.with(**attrs)` | 0 | New frozen `User`; original `user` is unchanged | Raises `ArgumentError` on unknown attribute name |
| `user.changes` | 0 | Frozen `Hash` of `{ Symbol => [original, current] }` (inner arrays frozen) | Fresh database snapshot returns `{}` |
| `User.update!(record)` with changes | 1 parameterized `UPDATE ... SET <changed columns> WHERE "users"."id" = $n RETURNING *` | Fresh frozen `User` snapshot with `changes == {}` | Raises `ValueRecord::RecordNotFound` when 0 rows match (1 query executed) |
| `User.update!(record)` without changes | 0 | Equivalent frozen `User` snapshot with `changes == {}` | Skips SQL entirely |

### Relation immutability and composition

Calling `User.active`, `.where(...)`, `.where.not(...)`, or `.order(...)` returns a new frozen `ValueRecord::Relation` and leaves earlier relation objects untouched. Scopes compose in any order with `.where` and `.order`, such as `User.active.where.not(email: nil)` or `User.where.not(email: nil).active`.

In PostgreSQL SQL generation, `where(email: nil)` emits `"users"."email" IS NULL` and `where.not(email: nil)` emits `"users"."email" IS NOT NULL`. Non-nil values always bind as positional parameters (`$1`, `$2`, ...).

### Change tracking baseline

Each `User` keeps the database snapshot it was loaded from as its baseline:

- Chained calls like `user.with(first_name: "Samuel").with(first_name: "Sam")` compare the final value against the database baseline, not the intermediate record.
- When a field returns to its baseline value, its key disappears from `changes`.
- `User.update!(record)` writes only the columns present in `record.changes`. Unchanged columns stay out of the `SET` clause.
- Because `User.update!` runs 0 queries when `record.changes` is empty, it does not round-trip to check whether an unchanged row still exists in the database.

## Executable scenarios

All four scenarios use the same four-row `users` fixture:

| id | first_name | last_name | email | active |
| --- | --- | --- | --- | --- |
| 10 | `"Avery"` | `"Chen"` | `"avery@example.com"` | `false` |
| 25 | `"Jordan"` | `"Lee"` | `nil` | `true` |
| 42 | `"Sam"` | `"Rivera"` | `"sam@example.com"` | `true` |
| 57 | `"Morgan"` | `"Patel"` | `"morgan@example.com"` | `true` |

Row 10 verifies that `active` excludes inactive rows. Row 25 verifies that `where.not(email: nil)` excludes `NULL` emails. Row 57 verifies that `order(id: :asc).first!` selects the lowest matching `id` (42) rather than an arbitrary row.

### Scenario 1: successful find and scoped read

**Setup.** The four fixture rows exist in `users`. Defining `User` and `scope :active` ran 0 queries.

```ruby
user = User.find(42)
user.full_name # => "Sam Rivera"
user.changes   # => {}

relation = User.active
               .where.not(email: nil)
               .order(id: :asc)

first_user    = relation.first!
optional_user = relation.first
```

**Expected behavior and query counts:**

1. `User.find(42)` runs **1** query: `SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1` with binds `[42]`. Returns frozen `User` with `id == 42`, `first_name == "Sam"`, `last_name == "Rivera"`, `changes == {}` (frozen `Hash`).
2. Reading `id`, `first_name`, `last_name`, `email`, `active`, `full_name`, and `changes` runs **0** queries. `user` does not respond to `save`, `reload`, or `destroy`.
3. Building `User.active`, `.where.not(email: nil)`, and `.order(id: :asc)` runs **0** queries. Each step returns a distinct frozen `ValueRecord::Relation`.
4. `relation.first!` runs **1** query: `SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" IS NOT NULL ORDER BY "users"."id" ASC LIMIT 1` with binds `[true]`. Returns frozen `User` equal to `user` (`id == 42`).
5. `relation.first` runs **1** query with the same SQL and binds. Returns frozen `User` (`id == 42`).

### Scenario 2: successful immutable edit and persistence

**Setup.** The four fixture rows exist in `users`, and `user = User.find(42)` has been loaded (1 query, `user.first_name == "Sam"`).

```ruby
renamed = user.with(first_name: "Samuel")

user.first_name    # => "Sam"
renamed.first_name # => "Samuel"
renamed.changes    # => { first_name: ["Sam", "Samuel"] }

saved = User.update!(renamed)
saved.first_name   # => "Samuel"
saved.changes      # => {}

# Short form on a fresh snapshot of row 42:
saved = User.update!(user.with(first_name: "Samuel"))
```

**Expected behavior and query counts:**

1. `user.with(first_name: "Samuel")` runs **0** queries. Returns a new frozen `User`. Original `user.first_name` stays `"Sam"` and `user.changes` stays `{}`.
2. `renamed.changes` runs **0** queries. Returns frozen `Hash` `{ first_name: ["Sam", "Samuel"] }`, with the inner `["Sam", "Samuel"]` array also frozen.
3. `user.with(nickname: "Sammy")` runs **0** queries and raises `ArgumentError`.
4. `User.update!(renamed)` runs **1** query: `UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *` with binds `["Samuel", 42]`. Unchanged columns (`last_name`, `email`, `active`) are omitted from `SET`. Returns a fresh frozen `User` with `first_name == "Samuel"`, `last_name == "Rivera"`, and `changes == {}`.
5. The short form `User.update!(user.with(first_name: "Samuel"))` runs **1** `UPDATE` query with the same SQL and binds, returning a frozen `User` with `first_name == "Samuel"` and `changes == {}`.

### Scenario 3: missing rows

**Setup.** The four fixture rows exist in `users`. For the update check, `missing_user = User.find(42)` is loaded (1 query), and row 42 is then deleted from `users` before `User.update!` runs.

```ruby
User.find(999_999)
# raises ValueRecord::RecordNotFound

User.active.where(email: "missing@example.com").first!
# raises ValueRecord::RecordNotFound

User.active.where(email: "missing@example.com").first
# => nil

User.update!(missing_user.with(first_name: "Ghost"))
# raises ValueRecord::RecordNotFound
```

**Expected behavior and query counts:**

1. `User.find(999_999)` runs **1** query: `SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1` with binds `[999_999]`. Raises `ValueRecord::RecordNotFound`.
2. `User.active.where(email: "missing@example.com").first!` runs **1** query: `SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" = $2 LIMIT 1` with binds `[true, "missing@example.com"]`. Raises `ValueRecord::RecordNotFound`.
3. `User.active.where(email: "missing@example.com").first` runs **1** query with the same SQL and binds. Returns `nil` (`NilClass`).
4. `User.update!(missing_user.with(first_name: "Ghost"))` runs **1** query: `UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *` with binds `["Ghost", 42]`. Because `RETURNING *` produces 0 rows, raises `ValueRecord::RecordNotFound`.

### Scenario 4: unchanged and reverted updates

**Setup.** The four fixture rows exist in `users`, and `user = User.find(42)` has been loaded (1 query, `user.first_name == "Sam"`, `user.last_name == "Rivera"`).

```ruby
saved_unchanged = User.update!(user)
saved_unchanged.changes # => {}

reverted = user.with(first_name: "Samuel").with(first_name: "Sam")
reverted.changes        # => {}

saved_reverted = User.update!(reverted)
saved_reverted.changes  # => {}

partial = user.with(first_name: "Samuel", last_name: "Ng").with(first_name: "Sam")
partial.changes         # => { last_name: ["Rivera", "Ng"] }
saved_partial = User.update!(partial)
```

**Expected behavior and query counts:**

1. `User.update!(user)` runs **0** queries. Returns an equivalent frozen `User` (`saved_unchanged == user`) with `changes == {}`.
2. `user.with(first_name: "Samuel").with(first_name: "Sam")` runs **0** queries. Returns frozen `User` equal to `user` with `changes == {}`.
3. `User.update!(reverted)` runs **0** queries. Returns an equivalent frozen `User` (`saved_reverted == user`) with `changes == {}`.
4. `partial` drops `first_name` from `changes` and retains only `{ last_name: ["Rivera", "Ng"] }` (0 queries). `User.update!(partial)` runs **1** query: `UPDATE "users" SET "last_name" = $1 WHERE "users"."id" = $2 RETURNING *` with binds `["Ng", 42]`, returning a frozen `User` with `changes == {}`.

## Deferred APIs

This section records the original first slice. The current library also supports
transactions, savepoints, adapter after-commit blocks, row locks, PostgreSQL time,
qualified column strings, bound ordering expressions, and optional implicit finder
ordering. It also supports opt-in schema files and migrations through
`require "value_record/migrations"`. See the README for these contracts.
The permanent boundaries below remain in force.

The following APIs are outside the first public slice:

- **Associations and eager loading.** `belongs_to`, `has_many`, `has_one`, `includes`, `preload`, and `eager_load`. When added later, associations will load explicitly and reading an association will never issue SQL.
- **Joins.** `joins` and `left_outer_joins`.
- **Query combinators and subqueries.** `or`, `and`, `merge`, CTEs, and nested subqueries.
- **Aggregates, grouping, and batching.** `count`, `sum`, `minimum`, `maximum`, `average`, `group`, `having`, `find_each`, and `in_batches`.
- **Additional writes.** `create!`, `delete!`, `insert_all`, `upsert_all`, `update_all`, and `delete_all`.
- **Composite primary keys.** Only a single-column primary key is supported in the first slice.
- **Transactions.** Explicit transaction blocks and savepoints.
- **Optimistic locking enforcement.** Stale-update detection via a version column.
- **Raw SQL expressions.** String `where` or `order` fragments, `Arel.sql`, and `find_by_sql`.

Three exclusions are permanent design boundaries rather than temporary deferrals:

- **Lifecycle callbacks.** No `before_*` or `after_*` hooks on persistence.
- **Default scopes.** Every filter on a query must be requested explicitly.
- **Non-PostgreSQL databases.** ValueRecord targets PostgreSQL only.

## Open design choices

Three design choices remain open past the first specification. Each needs a decision before its corresponding milestone starts.

### 1. Schema inference vs explicit field declaration

Ruby's `Data` class expects its member list when the class is defined, yet requiring a ValueRecord model must open no database connection and run no SQL. Three options compete here:

- **Explicit field declarations on the model.** Calling `attribute :first_name` or `fields :id, :first_name, ...` in `class User < ValueRecord::Record` gives `Data` its members at load time with zero I/O and clear static visibility for editors and type checkers, at the cost of repeating column names from the schema.
- **Lazy schema reflection on first query.** Keeping `class User < ValueRecord::Record` free of field lists matches the `README.md` snippet, but defers column discovery until the first query runs. That makes true `Data.define` inheritance awkward and leaves `User` without known attributes until a query hits PostgreSQL.
- **Generated schema definitions.** A generator writes column declarations into Ruby files checked into the repository, keeping zero runtime I/O and real `Data` classes while adding a code-generation step after migrations.

**Where this gets resolved.** During the model definition and record hydration design milestone, before implementing `ValueRecord::Record`.

### 2. Partial records

Once `select` allows fetching a subset of columns (for example `User.select(:id, :email)`), the library must decide what class to return and what happens when code reads an unselected field such as `first_name` or calls `full_name`:

- **Separate projection object.** Narrow `select` queries return a dedicated value object (such as a `Data` struct for the selected columns) rather than a `User`. Every `User` instance is guaranteed to hold all table columns and remain safe to pass to `User.update!`, at the cost of losing `User` instance methods on narrow queries.
- **Partial `User` raising on missing attributes.** Returning a `User` whose unselected attributes raise a missing-attribute error (similar to Active Record's `MissingAttributeError`) preserves `User` methods that only touch selected columns, while making `User.update!` and `full_name` fail at runtime if they touch an unloaded field.
- **Partial `User` defaulting unselected columns to `nil`.** This conflates SQL `NULL` with "column not fetched" and risks corrupting data or misleading callers; it is the weakest option.

**Where this gets resolved.** During the projection and column-selection (`select` and `pluck`) design milestone.

### 3. Optimistic locking

Because records are immutable snapshots detached from any database session, two callers can load row 42 concurrently, edit fields, and call `User.update!`. In the first slice, `User.update!` emits `SET <changed columns> WHERE "users"."id" = $n`, which gives last-write-wins semantics per modified column:

- **Per-column last-write-wins (first slice default).** Simple SQL, no required schema column, and edits to disjoint columns do not overwrite each other. Concurrent edits to the same column silently overwrite the earlier write.
- **Opt-in `lock_version` optimistic locking.** Adding `AND "users"."lock_version" = $m` to `WHERE` and incrementing `lock_version` in `SET` catches conflicting writes and raises a distinct stale-record error instead of silently overwriting, while requiring a `lock_version` column and a clear distinction between "row was deleted" (`RecordNotFound`) and "row was modified concurrently" (`StaleObjectError`).

**Where this gets resolved.** During the write-semantics and concurrency-control milestone, alongside transactions and `create!`/`delete!`.
