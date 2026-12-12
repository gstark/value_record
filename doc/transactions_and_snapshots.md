# Transactions and snapshots

## Connection and commit

`adapter.transaction` holds one PostgreSQL connection for the block. On the
same thread, all models that use that adapter share the connection. This
applies to `create!`, `update!`, `delete!`, `update_all`, `delete_all`,
`insert_all`, `insert_all!`, and `upsert_all`.

The block can read its own writes. Other connections cannot see those writes
until the outer transaction commits. On normal completion, the transaction
commits and returns the block value. If the block raises
`ValueRecord::Rollback`, the adapter rolls back and returns `nil`. Other
exceptions propagate after rollback. Nonlocal exits (`return`, `break`, and
`throw`) also roll back the transaction or savepoint rather than committing
implicitly; this is an intentional departure from Active Record 7.1+/8.1.

## Nested transactions

By default, a nested block joins the current transaction or savepoint.
It sends no additional `BEGIN`, `COMMIT`, or `SAVEPOINT`. If the nested block
raises `ValueRecord::Rollback`, it returns `nil` and marks the enclosing
transaction or savepoint for rollback. An exception that escapes a joined
block also marks it for rollback, even if the caller rescues the exception.

For a single batch, `insert_all`, `insert_all!`, and `upsert_all` execute
directly. For multiple batches, they call `transaction` with the default
options. All batches therefore join an open transaction.

Use `adapter.transaction(requires_new: true)` inside a transaction to create
a savepoint. Rescue a database error **outside the savepoint block**. The
adapter rolls back to the savepoint and releases it before the rescue runs.
The outer block can then continue. A successful savepoint release leaves
its writes subject to the outer transaction's commit or rollback.

## Snapshots after rollback

Each returned `ValueRecord::Record` or `ValueRecord::BulkInsertResult` is an
immutable snapshot of that statement's result. A rollback of the transaction
or a savepoint does not change, unfreeze, or invalidate the Ruby value.
For example, a record from `create!` can still report `persisted?` after
PostgreSQL has removed the row on rollback.

Treat a write as committed only if it survived every savepoint and the
outermost transaction committed. After rollback, read the database again
if you need its current state.

## Cleanup and retries

When the outer block exits, the adapter clears its transaction state.
`in_transaction?` returns `false` and `open_transactions` returns zero.
After a successful rollback, the pool can lend the idle connection again.
The pool discards an unusable or non-idle connection. The caller retains
ownership of a connection supplied through `Adapter.from_connection`.

ValueRecord never retries a transaction block implicitly. Application code
must decide whether to retry and start a new transaction.
