# Transactions and snapshots

## Connection and commit

`adapter.transaction` holds one PostgreSQL connection for the block. On the
same fiber, all models that use that adapter share the connection. This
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

## After-commit blocks

`adapter.after_commit { ... }` registers a block on this adapter and fiber.
It requires a block and returns `nil`. Outside a transaction, it runs at once.
Inside a transaction, it waits for the outermost successful commit.
This is a transaction feature, not a persistence callback. It adds no model hooks.

A released savepoint transfers its blocks to its parent. A savepoint rollback
removes its blocks, including blocks from nested savepoints. A joined transaction
shares its parent's rollback decision. An outer rollback, exception, nonlocal
exit, failed COMMIT, or lost connection discards the pending blocks.

Blocks run in registration order after transaction state is cleared and the
connection is returned to the pool. Inside a block, `in_transaction?` is false.
The block can open a new transaction and register another after-commit block.
If a block raises, the other blocks still run. The first error is then raised to
the caller of `transaction`. The database work stays committed. Successful blocks
do not change the return value of `transaction`.

When a borrowed connection already has an open transaction, ValueRecord uses a
savepoint for its outermost frame. Its blocks run when that savepoint is released.
The library cannot observe the owner's eventual commit or rollback.

## After-rollback blocks

`adapter.after_rollback { ... }` registers a block on this adapter and fiber.
It requires a block and returns `nil`. Use it to undo work that the database does
not hold, such as a stored file. Outside a transaction, the block is dropped.

The block runs once, when its savepoint or a transaction around it rolls back.
A released savepoint transfers its blocks to its parent. An exception, a
`Rollback`, a nonlocal exit, a failed COMMIT and a lost connection all count as
a rollback. A successful outermost commit discards the blocks.

Blocks of the outermost transaction run after the connection is returned to the
pool. Blocks of a savepoint run at once, inside the transaction around it.
If a block raises, the other blocks still run. The error that caused the rollback
keeps its place. Without such an error, the first error of a block is raised.

On a borrowed connection with an open transaction, the blocks are discarded when
the outermost savepoint is released. The library cannot observe a later rollback
by the owner.

## Row locks

Use `Model.lock` or `relation.lock` inside a transaction to retain a row lock
across statements. Locks last only until the transaction ends. The library does
not check whether a transaction is open. Without an explicit transaction, a lock
ends when the statement finishes.

`true` selects `FOR UPDATE`. `false` and `nil` remove a lock. A validated clause
can select another PostgreSQL row lock mode, name tables with `OF`, or specify
`NOWAIT` or `SKIP LOCKED`. Preloaded associations do not inherit the root lock.
Aggregate queries, distinct rows, grouping, having, locked predicate subqueries,
and bulk mutations reject locks before SQL.
