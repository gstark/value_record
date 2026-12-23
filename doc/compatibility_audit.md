# Compatibility audit against Active Record 8.1.4.1

## Scope and evidence

ValueRecord supports a subset of Active Record query methods on PostgreSQL.
It returns immutable values and requires explicit writes and association loads.
The [first public API](first_public_api.md) describes the original scope.
This audit includes later query, association and write methods.
This audit covers **129 distinct paired cases**. The comparator reports 87 matches
and 42 cases with classified differences. A match can still have a different Ruby
result class or PostgreSQL parameter format.

The [comparison spec](../reference/spec/reference_comparison_spec.rb) runs each
[named query](../reference/named_queries.rb) against the same
[fixtures](../spec/support/fixtures.rb). Each engine runs in its own Ruby process.
Only the [Active Record runner](../reference/active_record_runner.rb) uses the
[reference bundle](../gemfiles/reference.gemfile). The
[ValueRecord runner](../reference/value_record_runner.rb) checks loaded features
and gems. The packaging example checks the main lockfile and gem contents.

Each process runs the query twice. The first read starts with a cold schema cache.
The second uses the same connection and cache. This gives 258 paired observations.
The [comparator](../reference/comparator.rb) checks statement order, normalized SQL,
ordered binds with Ruby types, ordered rows, typed calculations, error kind and
application query counts. It checks the ValueRecord schema count separately.
The spec checks that each warm read repeats the cold result with zero schema queries.
It checks result classes and specific exceptions separately.

The counts exclude repeated calls for comparator tests, the deliberately incorrect
`mismatched_predicate_probe` and the [ValueRecord boundary examples](../reference/spec/compatibility_audit_spec.rb).
The two write families use PostgreSQL integration specs. These verify ValueRecord
behavior only. They have no paired comparisons.

## Verified query families matrix

Each named case counts once under its main operation. The Match and Differ columns
show the outcome after normalization. All paired cases run in the comparison spec.
The links give additional regression coverage.

| Family | Cases | Match | Differ | Verified behavior and specs |
| --- | ---: | ---: | ---: | --- |
| Basic reads, finders and existence | 32 | 31 | 1 | [Single keys, filters and misses](../spec/relation/finder_methods_spec.rb), [multiple keys, first, last, take and existence](../spec/relation/ordered_finders_spec.rb) |
| Scopes and composition | 11 | 11 | 0 | [Scope order](../spec/relation/scoping_spec.rb), [and, or, merge, rewhere, unscope, except and structural errors](../spec/relation/combinators_spec.rb) |
| Negation, arrays, ranges and subqueries | 14 | 12 | 2 | [NULL, empty sets, bounds and subqueries](../spec/relation/predicate_handlers_spec.rb), [negation](../spec/relation/where_clause_spec.rb) |
| Ordering, pagination and distinct | 7 | 5 | 2 | [Order, reorder, reverse, limit, offset and distinct toggles](../spec/relation/ordering_pagination_distinct_spec.rb) |
| Projections, aliases and `SqlExpression` | 5 | 3 | 2 | [Partial reads, reselect and expressions](../spec/relation/select_and_projection_spec.rb) |
| Joins and association filters | 15 | 15 | 0 | [Inner and outer joins](../spec/associations/joins_spec.rb), [nested paths and aliases](../spec/associations/nested_joins_spec.rb), [presence, absence and foreign scope merge](../spec/associations/association_filters_spec.rb) |
| Aggregates, group and having | 27 | 0 | 27 | [Counts, sums, extrema, averages and typed groups](../spec/relation/calculations_spec.rb). All 27 differ in SQL. Four also differ in value. |
| Scalar readers | 8 | 8 | 0 | [Pluck, pick, projection replacement, distinct keys, missing rows and ids](../spec/relation/pluck_spec.rb) |
| Keyset batching | 4 | 2 | 2 | [Batch boundaries, inclusive limits, descending keys and existing order](../spec/relation/batches_spec.rb) |
| Explicit eager loading | 3 | 0 | 3 | [Two associations, a filtered join and an unjoined filter](../spec/associations/includes_spec.rb), [nested loads](../spec/associations/nested_preloader_spec.rb) |
| Raw SQL fragments | 3 | 0 | 3 | `raw_where`, `raw_select` and `raw_order` in the comparison spec. See [bound expressions](../spec/sql_expression_spec.rb). |
| Immutable persistence and optimistic locking | 0 | — | — | [Create](../spec/persistence/create_spec.rb), [snapshot update](../spec/persistence/update_spec.rb), [patch and delete](../spec/persistence/patch_and_delete_spec.rb), [locking](../spec/persistence/optimistic_locking_spec.rb) |
| Bulk writes and transactions | 0 | — | — | [Update and delete](../spec/persistence/bulk_mutations_spec.rb), [insert](../spec/persistence/insert_all_spec.rb), [upsert](../spec/persistence/upsert_all_spec.rb), [transactions](../spec/transaction_spec.rb), [write visibility and rollback](../spec/persistence/transaction_integration_spec.rb) |
| **Total** | **129** | **87** | **42** | |

## Classified intentional differences

Names in backticks in the evidence column identify cases in the
[comparison spec](../reference/spec/reference_comparison_spec.rb).
The [boundary spec](../reference/spec/compatibility_audit_spec.rb) also checks
rejected calls with the adapter attached. It counts schema and transaction
statements as well as application queries.

| Area | Behavior and reason | Regression evidence |
| --- | --- | --- |
| Immutable records | A `Record` implements [Ruby `Data` value semantics](record_data_design.md). Class and attributes determine equality. `with` returns a new frozen value. Use class methods for persistence. Instance `save`, `save!`, `update`, `destroy` and `reload` raise `NoMethodError` with zero SQL. This preserves the original snapshot. | [Record equality and API](../spec/record_spec.rb), [deep immutability](../spec/record_immutability_spec.rb), [update and clean snapshots](../spec/persistence/update_spec.rb), boundary spec |
| Lifecycle and scope | There are no persistence callbacks, model validations, `default_scope` or ambient `current_scope`. Explicit scopes keep each filter visible. Missing methods raise `NoMethodError` with zero SQL. | [Scope isolation](../spec/relation/scoping_spec.rb), [record API](../spec/record_spec.rb), boundary spec |
| Association reads | `record.association(:company)` raises `ValueRecord::Associations::AssociationNotLoadedError` with zero SQL until explicitly loaded. Use `preload`, `includes` or the preloader. A join alone leaves associations unloaded. This prevents hidden queries. | `users_joining_company_and_posts`, [association state](../spec/associations/state_spec.rb), [preloader](../spec/associations/preloader_spec.rb), boundary spec |
| Partial records | Active Record returns a partial model and adds a nil `id` when the selection omits it. ValueRecord returns a deeply frozen `Projection` with only the selected columns. A missing reader raises `NoMethodError`. A missing `fetch` raises `KeyError`. Class `update!` raises `TypeError`. This separates omitted attributes from SQL NULL. | `partial_users`, `aliased_users`, `reselected_users`, `distinct_companies`, `repeated_companies`, [projection checks](../spec/relation/select_and_projection_spec.rb) |
| SQL fragments | Active Record executes the tested strings. ValueRecord rejects raw fragments in `where`, `select` and `order` with `ArgumentError` and zero SQL. Wrap a trusted fragment in `ValueRecord::SqlExpression`. Bind its values. This makes the SQL boundary explicit. | `raw_where`, `raw_select`, `raw_order`, `user_summaries`, [expression checks](../spec/sql_expression_spec.rb) |
| Pagination and binds | Active Record binds pagination. ValueRecord emits validated integer literals for `LIMIT` and `OFFSET`. Its codecs serialize predicates for PostgreSQL. For example, Ruby `true` becomes `"t"`. The comparator converts trailing pagination to integer binds and retains executed SQL and wire values. This separates transport differences from changes to the predicate. | `active_contacts_page`, `find_user_42_string`, [typed execution](../spec/relation/execution_spec.rb) |
| Schema cache | Active Record counts connection setup in schema events. ValueRecord reads metadata once per table that needs it in these cases. It can skip metadata for constant projections and known result types. This avoids repeated catalog reads. | `find_user_42`, `exists`, `included_users`, [schema cache](../spec/schema/cache_spec.rb) |
| Errors and optimistic locking | A missing key in `find` raises `ValueRecord::RecordNotFound`. A failed version check on an existing row raises `ValueRecord::StaleRecordError`. Locking is opt-in. Persistence removes the driver cause from `ValueRecord::ConstraintViolation` and its subclasses (`cause: nil`). This protects row values while preserving the SQL state and constraint name. | `missing_user`, `find_partly_missing`, [stale and deleted rows](../spec/persistence/optimistic_locking_spec.rb), [sanitized write errors](../spec/persistence/bulk_mutations_spec.rb) |
| Bounded aggregates | ValueRecord applies the order and limit inside a subquery. The aggregate sees only the selected rows. For sum, minimum, maximum and average, Active Record limits the aggregate result. Both engines count two rows for the bounded count. | `limited_user_count`, `limited_user_id_sum`, `limited_user_id_minimum`, `limited_user_id_maximum`, `limited_user_id_average`, [offset cases](../spec/relation/calculations_spec.rb) |
| Empty predicates | Both engines skip a standalone `none`. ValueRecord executes `WHERE 1=0` for `where(id: [])`. Active Record skips that query. A `none` subquery keeps the false predicate inside the outer statement. Active Record adds parentheses. This preserves the subquery as a SQL expression. | `no_users`, `empty_ids`, `no_author_posts`, [predicate handlers](../spec/relation/predicate_handlers_spec.rb) |
| Eager loading | `includes` keeps parent selection separate from loading children. A filter on an unjoined included table raises `ArgumentError` with zero SQL. Active Record infers a `LEFT OUTER JOIN`. Use `joins` or `left_joins` explicitly. `references` raises `NoMethodError`. A partial selection with `includes` raises `ArgumentError` before any application SQL. | `included_users`, `included_authors`, `implicit_company_join`, [loading and joins](../spec/associations/includes_spec.rb), boundary spec |
| Batch order | `find_each` and `find_in_batches` reject an existing relation order or offset with `ArgumentError` and zero SQL. This gives the primary key cursor full control of iteration. Active Record replaces the tested email order with primary key order. Use the batch method's `order: :desc` option to reverse the scan. | `ordered_each`, `descending_each`, [batch validation](../spec/relation/batches_spec.rb), boundary spec |
| Bulk writes | Unfiltered `update_all` and `delete_all` require the keyword `allow_unfiltered: true`. Both reject `joins`, `limit`, `offset`, `order`, `distinct`, `select`, `group`, `having` and `lock` with `ArgumentError` before SQL, even with permission. These checks prevent a write from silently affecting more rows than requested. | [Bulk mutation checks](../spec/persistence/bulk_mutations_spec.rb), boundary spec |
| Transaction snapshots | Only normal block completion commits; exceptions and nonlocal exits (`return`, `break`, `throw`) roll back (intentional departure from Active Record 7.1+/8.1). Joined nested failures mark the enclosing transaction for rollback. Use `requires_new: true` for a savepoint. Rollback leaves returned records and bulk results unchanged. Each value describes a statement result. Only the outer commit establishes durability. | [Nested transactions](../spec/transaction_spec.rb), [rollback and visibility](../spec/persistence/transaction_integration_spec.rb), [snapshot contract](transactions_and_snapshots.md) |

### Query results and SQL differences

The five users have IDs 42 through 46. These results apply to both reads.

| Case | Observed result |
| --- | --- |
| `find_two`, `find_duplicate`, `find_partly_missing` | Both engines return IDs 42 and 43 for two distinct keys. Both return one row for `[42, 42]`. ValueRecord keeps the multi-key `IN ($1)` query. Active Record uses equality with a bound limit of one. Both raise their own `RecordNotFound` for keys 42 and 999. Each case uses one query. |
| `first_two`, `last_user`, `last_two`, `bounded_last` | Results are `[42, 43]`, `46`, `[45, 46]` and `43`. The bounded last row belongs to the first two ordered rows. `take` and `take(2)` add no implicit order. The fixture comparison does not guarantee order for unordered SQL. |
| Existence and scalar reads | Unfiltered `exists?` and `any?` return true. `none?` and `empty?` return false. Key 42 and Sam's email exist. Key 999 does not. `pluck` replaces the earlier selection. Distinct company IDs are `[1, 2, nil]`. The two-column pick returns `[42, "sam@example.com"]`. The missing pick returns `nil`. |
| `user_batches`, `descending_each` | Batch size two gives `[[42, 43], [44, 45], [46]]`. Descending iteration gives `[46, 45, 44, 43, 42]`. Each scan uses three queries. |
| `bounded_each` | Both engines return `[43, 44, 45]` in two queries. ValueRecord binds the finish key first. On page two it replaces the inclusive start with `id > 44`. Active Record retains the redundant `id >= 43` predicate. The spec checks each SQL statement and bind sequence. |
| `included_users` | Both engines use one query each for users, companies and posts. Users 42 and 43 belong to North Press (1). Users 44 and 45 belong to Oak Studio (2). User 46 has no company. Post IDs by user are `[[1, 2], [3], [4], [], []]`. ValueRecord orders collections by primary key. Active Record leaves the posts query unordered. |
| `included_authors` | A published-post join selects users 42 and 43. Active Record loads only matching posts `[[1], [3]]` in the join. ValueRecord loads both full collections `[[1, 2], [3]]` in a second query. Draft 2 belongs to user 42. See [association loading](associations_loading.md). |
| Calculations | ValueRecord aliases aggregate columns and selects group keys first. Active Record selects the aggregate first. Parentheses around the tested `having` expression also differ. The comparator preserves key types, including NULL and composite keys. It ignores group enumeration order. |

The bounded cases use `order(:id).limit(2)` except for the minimum.
The minimum uses descending order so the selected window excludes the smallest ID.
The bounded count keeps its literal limit inside a subquery in ValueRecord.
Active Record binds this limit and removes the order.

| Operation | Active Record | ValueRecord |
| --- | ---: | ---: |
| `count` | 2 | 2 |
| `sum(:id)` | 220 | 85 |
| `minimum(:id)` | 42 | 45 |
| `maximum(:id)` | 46 | 43 |
| `average(:id)` | 44.0 | 42.5 |

## Cold vs warm schema query comparison

The table counts each named case once per engine. Application counts apply to
each read. **Both engines recorded zero schema queries on all 129 warm reads.**
The cold Active Record counts include connection setup. They can change with
the PostgreSQL environment. The tests allow these counts to vary.

| Case | Active Record cold schema | ValueRecord cold schema | Active Record application | ValueRecord application |
| --- | ---: | ---: | ---: | ---: |
| `no_users` | 0 | 0 | 0 | 0 |
| `find_user_42` | 12 | 1 | 1 | 1 |
| `exists` | 10 | 0 | 1 | 1 |
| `exists_id` | 12 | 1 | 1 | 1 |
| `pluck_email` | 10 | 0 | 1 | 1 |
| `ordered_ids` | 12 | 1 | 1 | 1 |
| `pick_missing` | 10 | 1 | 1 | 1 |
| `empty_ids` | 10 | 1 | 0 | 1 |
| `no_author_posts` | 11 | 2 | 1 | 1 |
| `user_batches` | 12 | 1 | 3 | 3 |
| `bounded_each` | 12 | 1 | 2 | 2 |
| `ordered_each` | 12 | 0 | 1 | 0 |
| `included_users` | 16 | 3 | 3 | 3 |
| `included_authors` | 15 | 2 | 1 | 2 |
| `implicit_company_join` | 15 | 0 | 1 | 0 |
| **All 129 cases, including cases omitted above** | **1,499** | **103** | **132** | **129** |

ValueRecord needed no metadata for 38 cases. It read one table for 80 cases,
two tables for 10 cases and three tables for one case. A table in a join
does not always need a schema lookup. The executor can use the base table
alone when it only maps base records.

The boundary spec measures partial `select` with `includes` separately.
ValueRecord reads the column list once on a cold cache to check completeness.
It raises `ArgumentError` with zero application queries on both reads.
The warm rejection runs zero SQL.

## Unresolved discrepancies

None. The audit classifies all 42 differences in the paired cases.

## Additional PostgreSQL features

These additions have direct regression tests. They do not change the 129 paired
cases above.

| Feature | Contract | Evidence |
| --- | --- | --- |
| Time of day | `time` and `time[]` use frozen UTC `Time` values anchored to 2000-01-01. The PostgreSQL `24:00:00` sentinel uses the next midnight. Input dates and zones are ignored. `timetz` remains unsupported. | [Time codec](../spec/types/time_of_day_spec.rb) |
| Row locks | Validated lock clauses apply to all readers and batches. Preloads lock only the root. Unsupported combinations fail before SQL. Locks end with the transaction. | [Lock contention and readers](../spec/relation/lock_spec.rb) |
| After-commit blocks | Adapter blocks run after transaction cleanup and pool checkin. Savepoint rollback discards its blocks. A borrowed outer transaction runs blocks at savepoint release. There are still no persistence callbacks. | [Commit and rollback behavior](../spec/after_commit_spec.rb) |
| After-rollback blocks | Adapter blocks run when their savepoint or a transaction around it rolls back. The outermost ones run after pool checkin. The original error is kept. | [Rollback blocks](../spec/after_rollback_spec.rb) |
| Qualified columns and expressions | Plain `table.column` strings are quoted in ordering, projections, scalar readers and groups. Bound ordering expressions support reversal. Raw SQL fragments still require `SqlExpression`. | [Qualified queries](../spec/relation/qualified_expressions_spec.rb) |
| Implicit finder order | An inherited, optional column orders `first`, `last` and `reverse_order`, followed by the primary key. It does not affect other readers or batches. | [Finder order](../spec/relation/implicit_order_spec.rb) |
