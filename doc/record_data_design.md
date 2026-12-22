# Record data design

## Context

`ValueRecord::Record` has two requirements that pull against each other in Ruby. Models must behave like frozen Ruby `Data` values (`with`, `deconstruct`, `deconstruct_keys`, `to_h`, `members`, `==`, `eql?`, `hash`), and requiring a model file must open no database connection and run zero SQL.

Ruby's built-in `::Data.define` fixes its member list in C at class definition time. Directly subclassing `::Data` produces a class whose `.new` raises `NoMethodError`, and calling `::Data.define` with no arguments freezes an empty member list permanently. We prototyped both options in `spec/record_design_spike_spec.rb` before implementing `ValueRecord::Record`.

## Decision

Choose **Option B**: `class User < ValueRecord::Record` implementing Ruby `Data` semantics directly in Ruby, with lazy schema-bound members by default and optional explicit `fields` declarations.

Reject **Option A** (`User = ValueRecord::Record.define(...)` wrapping literal `::Data.define`). Literal `::Data` works well when columns are static and declared up front, but it fails three requirements of `ValueRecord`:

1. **Cold-boot schema inference.** `::Data.define` needs every member name when the class is defined. Inferring columns later from PostgreSQL is impossible without redefining the class.
2. **Stable class identity across schema changes.** Adding a column to a `::Data.define` class requires building a new class with a new `object_id`. Instances of the new class fail `instance_of?`, `is_a?`, and `case`/`in` pattern matching against any reference to the original class.
3. **Hidden change-tracking baselines.** Storing `@baseline` as a `::Data` member leaks it into `members`, `to_h`, `deconstruct`, `inspect`, `==`, `eql?`, `hash`, and `with`. Storing it in a hidden instance variable does not survive built-in `::Data#with`, which reconstructs via `self.class.new(**to_h, **kwargs)` and drops extra instance variables.

## Comparison

| Dimension | Option A: `Record.define` (`::Data.define`) | Option B: `class User < ValueRecord::Record` (Chosen) |
| --- | --- | --- |
| Class syntax (`README.md` alignment) | Requires `User = ValueRecord::Record.define(...)` or `class User < ValueRecord::Record.define(...)`. Breaks the `README.md` syntax. | Matches `class User < ValueRecord::Record` directly. |
| `Data` inheritance | `user.is_a?(::Data)` is `true`. | `user.is_a?(::Data)` is `false`. Implements Ruby `Data` semantics (`frozen?`, `with`, `to_h`, `members`, `==`, `eql?`, `hash`, `inspect`, `deconstruct`, `deconstruct_keys`). |
| Cold boot with zero DB I/O | Only works if every column is listed manually in Ruby code. | Works for both inferred and explicit models with zero DB I/O at require time. |
| Inferred schema discovery | Not possible without replacing the class constant after a query. | Binds schema columns on first query or explicit schema bind without replacing `User`. |
| Explicit field declaration | Mandatory on every model. | Optional via `fields :id, :first_name, ...` on the same base class. |
| Domain methods and inheritance | Methods live in a `define` block or subclass of an anonymous `Data` class. | Standard Ruby class methods, instance methods, mixins, and inheritance. |
| Class identity across schema changes | Breaks. Adding a column creates a new class (`object_id` changes, `instance_of?` returns `false`). | Preserved. `User.object_id` never changes, and old and new snapshots both satisfy `instance_of?(User)`. |
| Hidden baseline metadata isolation | Leaks if stored as a member; dropped by built-in `Data#with` if stored as an ivar. | Kept in reserved `@__vr_baseline` outside attribute ivars. Excluded from `members`, `to_h`, `==`, `eql?`, `hash`, `inspect`, and preserved across `with`. |
| Pattern matching (`deconstruct` / `deconstruct_keys`) | Built into C-level `::Data`. | Implemented directly. Supports `in User(first_name: "Sam", last_name: last)` and `in User[42, "Sam", *]`; unknown keys do not match and do not raise. |

## Chosen public syntax

Default syntax infers columns from PostgreSQL at query or bind time, with zero I/O at require time:

```ruby
class User < ValueRecord::Record
  scope :active, -> { where(active: true) }

  def full_name
    "#{first_name} #{last_name}"
  end
end
```

Optional explicit syntax declares fields up front for offline pure-Ruby construction, strict static contracts, or codebases that do not want schema inference:

```ruby
class User < ValueRecord::Record
  fields :id, :first_name, :last_name, :email, :active
end
```

`README.md` already uses this syntax and needs no rewrite.

## How schema binding and live schema changes work

Each model subclass owns an included reader module (`GeneratedReaders`) for attribute readers, keeping user-defined domain methods ahead in Ruby's method lookup order.

- **Cold boot on an inferred model.** Defining `class User < ValueRecord::Record` runs zero SQL and leaves `User.schema_loaded?` as `false`. Calling `User.new(...)` before any schema is known raises `SchemaNotLoadedError` instead of opening a connection or accepting arbitrary keys.
- **Offline construction on an explicit model.** Declaring `fields :id, :first_name, :last_name` binds the schema immediately in pure Ruby so `User.new(...)` works without a database.
- **Column addition.** Refreshing schema to add `:nickname` defines a guarded reader on the included reader module without replacing `User`. Earlier frozen snapshots keep their original `members` and `to_h`, return `false` for `respond_to?(:nickname)`, raise `NoMethodError` on `old_user.nickname`, and raise `ArgumentError` on `old_user.with(nickname: ...)`. New snapshots expose `nickname` and allow `with(nickname: ...)`.
- **Column removal.** Refreshing schema to drop `:last_name` removes the method from the included reader module and demotes `:last_name` from the universal-column fast path (so re-adding it later installs a guarded reader). New snapshots drop `:last_name` from `members`, `to_h`, `respond_to?`, `new`, and `with`. Earlier frozen snapshots remain readable via a snapshot-scoped `method_missing` fallback backed by their frozen layout and instance variables.
- **Per-column ivar storage.** Simple identifier columns (excluding the `@__vr_*` internal prefix) are stored directly in per-column instance variables (`@id`, `@first_name`, ...), while non-identifier or prefixed column names fall back to a frozen `@__vr_extra` hash. Columns present in every layout the class has ever published use plain `attr_reader` (matching `::Data` read speed); columns absent from any published or unmarshaled layout use a `defined?(@col)` guarded reader so old snapshots raise `NoMethodError`. `to_h` builds and returns a frozen `Hash` per call, matching `::Data#to_h`.

All five behaviors are verified as executable examples in `spec/record_design_spike_spec.rb`.

## Costs and tradeoffs

1. **`is_a?(::Data)` is `false`.** Code that switches on `case obj; when Data` will not match a `ValueRecord::Record`. Callers get `Data` behavior and `is_a?(ValueRecord::Record)` instead of `::Data` ancestry.
2. **Per-instance overhead.** Storing columns in per-column instance variables with a shared frozen `SchemaLayout` and `@__vr_baseline` self-reference on clean snapshots keeps retained memory close to C-level `Data.define` and matches `::Data` on hot attribute reads, at the cost of allocating a frozen `Hash` on `to_h` (matching `::Data#to_h`).
3. **Positional pattern matching order.** On inferred models, `deconstruct` follows the column order returned by PostgreSQL, which can change across migrations. Prefer keyword pattern matching (`in User(first_name: "Sam", last_name: last)`) for inferred models, or declare `fields` when callers depend on positional destructuring.
4. **Offline `.new` on inferred models.** Calling `User.new(...)` before any query or schema bind raises `SchemaNotLoadedError`. Callers that need offline construction in unit tests or pure-Ruby code must either bind the schema first or declare explicit `fields`.

## Fallback plan

If inferred schema readers ever conflict with strict static analysis, sorbet/RBS tooling, or zero-downtime deployment rules, any model can opt into explicit `fields :col1, :col2, ...` on the exact same `ValueRecord::Record` base class. No callers, scopes, domain methods, or query chains need to change.
