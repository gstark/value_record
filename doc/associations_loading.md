# Association Loading Specification

ValueRecord keeps SQL joins and eager association loading separate and explicit. Records never lazy-load associations on read; every loaded association must be requested on the relation (or via `ValueRecord::Associations::Preloader`) and is attached as a deeply frozen value on each returned snapshot.

## `preload` and `includes`

Both `Relation#preload(*associations)` and `Relation#includes(*associations)` attach eagerly loaded associations through `ValueRecord::Associations::Preloader` after the primary query executes.

- **Query strategy**: 1 primary `SELECT` for the base model, followed by 1 batched `SELECT ... WHERE fk IN ($1, ...)` query per distinct association level (chunked by batch size; no N+1 queries and no implicit `LEFT OUTER JOIN` column aliasing).
- **Immutability & zero chain-time SQL**: Calling `preload` or `includes` returns a new deeply frozen `ValueRecord::Relation`, snapshots mutable arguments, validates every association name and nested path against declared reflections immediately with 0 SQL, and leaves `to_sql` / `compiled_query` unchanged.
- **Frozen snapshots**: Returned records have `record.association_loaded?(name) == true` and deeply frozen association values (`nil` for unmatched `belongs_to`/`has_one`, frozen `Array` of frozen records in ascending primary-key order for `has_many`, or in its declared `order:` and then the primary key). Reading loaded associations runs 0 SQL.
- **Deduplication**: Repeated or overlapping paths across chained `preload`, `includes`, and `merge` calls (for example `User.preload(:company, :posts).includes(:company, posts: :author)`) are merged into a single spec tree before preloading so each association level is queried once.
- **Short-circuiting**:
  - `relation.none` runs 0 queries and returns `[].freeze`.
  - When the primary query returns 0 rows, 0 preload queries are executed and `[].freeze` is returned.
  - Aggregates (`count`, `sum`, `minimum`, `maximum`, `average`) and `exists?` run only their SQL query and skip preloading.
- **Finder support**: `to_a`, `each`, `first`, `last`, `take`, `find`, `find_by`, `find_in_batches`, and `find_each` all run preloading on the materialized records (per batch for batch finders).

```ruby
users = User.includes(:company, posts: :author).order(:id).to_a
users.first.association(:company)                    # => frozen Company (0 SQL)
users.first.association(:posts).first.association(:author) # => frozen User (0 SQL)
```

## Combining `joins` and `includes`

Use `joins` or `left_joins` to filter or order base rows by associated tables, and `includes` (or `preload`) to attach associated snapshots onto the matched parents:

```ruby
# Filter parents by published posts, deduplicate parents, and preload each matched parent's posts:
User.joins(:posts).where(posts: {published: true}).distinct.includes(:posts).order(:id).to_a

# Chaining order between includes and joins does not matter:
User.includes(:company).joins(:company).where(companies: {name: "North Press"}).to_a

# Match parents without posts and preload :company and :posts ([] loaded, frozen):
User.left_joins(:posts).where(posts: {id: nil}).includes(:company, :posts).to_a
```

### Exact semantics of `joins` + `includes`

1. **Parent filtering vs. preloaded children**: A `JOIN` + `WHERE` filters which **parent rows** are selected by the primary query. `includes` / `preload` then loads each matched parent's **full** declared association in a separate batched query. For example, if User 42 has one published post (id 1) and one draft post (id 2), `User.joins(:posts).where(posts: {published: true}).distinct.includes(:posts)` returns User 42 with `user.association(:posts)` containing `[post 1, post 2]`.
2. **Duplicate parents**: Without `.distinct`, a one-to-many `joins(:posts)` returns one base `User` snapshot per matching joined row, and each returned snapshot receives its preloaded associations (loaded once per distinct parent key). Add `.distinct` when you want one snapshot per parent.
3. **No implicit `LEFT OUTER JOIN` rewriting**: `includes` never rewrites the primary SQL into an aliased `LEFT OUTER JOIN` and never drops preload queries.

## Why Conditions on Included Tables Require Explicit Joins

Unlike Active Record's `includes(...).references(...)` heuristic, ValueRecord does not infer SQL joins from `where` predicates on included tables. Implicit join rewriting conflates parent filtering with child hydration, introduces unexpected row multiplication, and silently changes query plans depending on predicate shape.

When a filter references an included or preloaded table that has not been joined:

```ruby
User.includes(:company).where(companies: {name: "North Press"})
# => ArgumentError: cannot filter on included table "companies" without an explicit join;
#    includes does not implicitly join associations — add .joins(:company) or .left_joins(:company)
```

Add `.joins(:company)` or `.left_joins(:company)` explicitly so the join type (inner vs. outer), aliasing, and deduplication (`.distinct`) are visible at the call site.

## Combinators

- `unscope(:includes)`, `unscope(:preload)`, `except(:includes, :preload)` clear only the named eager-load clause.
- `merge` combines same-model `includes` and `preload` specs cleanly and preserves base eager loads when merging a foreign filter scope on an explicitly joined table (for example `User.joins(:posts).includes(:company).merge(Post.where(published: true))`).
- `or` and `and` treat `includes` and `preload` as structural clauses: both sides must have matching `includes_values` and `preload_values`.

## Error Boundaries

All invalid specifications fail explicitly rather than silently dropping preloads or rewriting SQL:

| Condition | Error | SQL executed |
| --- | --- | --- |
| Unknown top-level or nested association (`User.includes(:missing)`, `User.preload(posts: :missing)`) | `ValueRecord::Associations::UnknownAssociationError` | 0 |
| Duplicate key in the same spec Hash (`User.includes(:posts => :author, "posts" => :user)`) | `ValueRecord::Associations::InvalidAssociationError` | 0 |
| Empty Hash/Array, invalid type, raw SQL string, `Arel::Nodes::SqlLiteral`, `SqlExpression`, or non-association model | `ArgumentError` | 0 |
| Filtering on an included or preloaded table without an explicit join (`User.includes(:company).where(companies: {name: "North Press"})`) | `ArgumentError` | 0 |
| Merging a foreign scope that carries `includes` or `preload` (`User.joins(:posts).merge(Post.includes(:user))`) | `ArgumentError` | 0 |
| Mismatched `includes` or `preload` across `or` / `and` | `ArgumentError` | 0 |
| Executing `includes` or `preload` with a partial or custom `select` projection (`User.select(:id, :email).includes(:company).to_a`) | `ArgumentError` | 0 application queries |
| Multiple target rows matching a `has_one` association | `ValueRecord::Associations::AmbiguousHasOneError` | Primary + preload query |
