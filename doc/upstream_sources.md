# Upstream sources

ValueRecord adapts selected SQL AST, visitor, collector, clause, and predicate builder code from Ruby on Rails Active Record and Arel. This document pins the exact upstream revision, maps every adapted local file to its upstream path and feature area, inventories reference upstream paths, sets local adaptation boundaries, and defines the required file header.

For the manual workflow used to evaluate and port future upstream fixes, see `doc/upstream_update_playbook.md`. ValueRecord does not run automatic Rails synchronization.

## Pinned upstream revision

| Field | Value |
| --- | --- |
| Repository | `https://github.com/rails/rails` |
| Tag | `v8.1.4.1` |
| Annotated tag object SHA | `40179933e3c89626291a29b6e1a7f9b726d55e19` |
| Resolved commit SHA | `3f290b759c8e2ffe7c257951b1255740751355e4` |
| License | MIT (`activerecord/MIT-LICENSE`, retained in `THIRD_PARTY_NOTICES.md`) |

Every path below was verified against the `rails/rails` Git tree at commit `3f290b759c8e2ffe7c257951b1255740751355e4` and the installed `activerecord-8.1.4.1` gem.

## Adapted file map

Every file in `lib/value_record/` that carries a Rails or Arel MIT attribution header is listed below (65 files total). Feature area tags match the classification rubric in `doc/upstream_update_playbook.md`:

- `arel-ast` (39 files): Arel core, table/attributes, SELECT manager, predications, expressions, and SELECT/predicate/expression AST nodes.
- `dml-write-nodes` (8 files): INSERT, UPDATE, and DELETE managers and statement/value nodes.
- `pg-visitor-binds` (10 files): Arel visitors, PostgreSQL SQL visitor, bind/string collectors, and bind/casted value nodes.
- `bound-sql` (2 files): `SqlLiteral` and `BoundSqlLiteral` nodes.
- `where-clause` (1 file): `WhereClause` boolean composition, inversion, merging, and contradiction checks.
- `predicate-builder` (5 files): `PredicateBuilder` and value handlers.

| Local file | Upstream source path | Feature area |
| --- | --- | --- |
| `lib/value_record/arel.rb` | `activerecord/lib/arel.rb` | `arel-ast` |
| `lib/value_record/arel/alias_predication.rb` | `activerecord/lib/arel/alias_predication.rb` | `arel-ast` |
| `lib/value_record/arel/attributes/attribute.rb` | `activerecord/lib/arel/attributes/attribute.rb` | `arel-ast` |
| `lib/value_record/arel/collectors/bind.rb` | `activerecord/lib/arel/collectors/bind.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/collectors/composite.rb` | `activerecord/lib/arel/collectors/composite.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/collectors/plain_string.rb` | `activerecord/lib/arel/collectors/plain_string.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/collectors/sql_string.rb` | `activerecord/lib/arel/collectors/sql_string.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/delete_manager.rb` | `activerecord/lib/arel/delete_manager.rb` | `dml-write-nodes` |
| `lib/value_record/arel/errors.rb` | `activerecord/lib/arel/errors.rb` | `arel-ast` |
| `lib/value_record/arel/expressions.rb` | `activerecord/lib/arel/expressions.rb` | `arel-ast` |
| `lib/value_record/arel/factory_methods.rb` | `activerecord/lib/arel/factory_methods.rb` | `arel-ast` |
| `lib/value_record/arel/insert_manager.rb` | `activerecord/lib/arel/insert_manager.rb` | `dml-write-nodes` |
| `lib/value_record/arel/nodes.rb` | `activerecord/lib/arel/nodes.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/ascending.rb` | `activerecord/lib/arel/nodes/ascending.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/binary.rb` | `activerecord/lib/arel/nodes/binary.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/bind_param.rb` | `activerecord/lib/arel/nodes/bind_param.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/nodes/bound_sql_literal.rb` | `activerecord/lib/arel/nodes/bound_sql_literal.rb` | `bound-sql` |
| `lib/value_record/arel/nodes/casted.rb` | `activerecord/lib/arel/nodes/casted.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/nodes/count.rb` | `activerecord/lib/arel/nodes/count.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/delete_statement.rb` | `activerecord/lib/arel/nodes/delete_statement.rb` | `dml-write-nodes` |
| `lib/value_record/arel/nodes/descending.rb` | `activerecord/lib/arel/nodes/descending.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/equality.rb` | `activerecord/lib/arel/nodes/equality.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/false.rb` | `activerecord/lib/arel/nodes/false.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/full_outer_join.rb` | `activerecord/lib/arel/nodes/full_outer_join.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/function.rb` | `activerecord/lib/arel/nodes/function.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/grouping.rb` | `activerecord/lib/arel/nodes/grouping.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/in.rb` | `activerecord/lib/arel/nodes/in.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/inner_join.rb` | `activerecord/lib/arel/nodes/inner_join.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/insert_statement.rb` | `activerecord/lib/arel/nodes/insert_statement.rb` | `dml-write-nodes` |
| `lib/value_record/arel/nodes/join_source.rb` | `activerecord/lib/arel/nodes/join_source.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/matches.rb` | `activerecord/lib/arel/nodes/matches.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/named_function.rb` | `activerecord/lib/arel/nodes/named_function.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/nary.rb` | `activerecord/lib/arel/nodes/nary.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/node.rb` | `activerecord/lib/arel/nodes/node.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/node_expression.rb` | `activerecord/lib/arel/nodes/node_expression.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/ordering.rb` | `activerecord/lib/arel/nodes/ordering.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/outer_join.rb` | `activerecord/lib/arel/nodes/outer_join.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/right_outer_join.rb` | `activerecord/lib/arel/nodes/right_outer_join.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/select_core.rb` | `activerecord/lib/arel/nodes/select_core.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/select_statement.rb` | `activerecord/lib/arel/nodes/select_statement.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/sql_literal.rb` | `activerecord/lib/arel/nodes/sql_literal.rb` | `bound-sql` |
| `lib/value_record/arel/nodes/string_join.rb` | `activerecord/lib/arel/nodes/string_join.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/table_alias.rb` | `activerecord/lib/arel/nodes/table_alias.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/terminal.rb` | `activerecord/lib/arel/nodes/terminal.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/true.rb` | `activerecord/lib/arel/nodes/true.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/unary.rb` | `activerecord/lib/arel/nodes/unary.rb` | `arel-ast` |
| `lib/value_record/arel/nodes/unqualified_column.rb` | `activerecord/lib/arel/nodes/unqualified_column.rb` | `dml-write-nodes` |
| `lib/value_record/arel/nodes/update_statement.rb` | `activerecord/lib/arel/nodes/update_statement.rb` | `dml-write-nodes` |
| `lib/value_record/arel/nodes/values_list.rb` | `activerecord/lib/arel/nodes/values_list.rb` | `dml-write-nodes` |
| `lib/value_record/arel/order_predications.rb` | `activerecord/lib/arel/order_predications.rb` | `arel-ast` |
| `lib/value_record/arel/predications.rb` | `activerecord/lib/arel/predications.rb` | `arel-ast` |
| `lib/value_record/arel/select_manager.rb` | `activerecord/lib/arel/select_manager.rb` | `arel-ast` |
| `lib/value_record/arel/table.rb` | `activerecord/lib/arel/table.rb` | `arel-ast` |
| `lib/value_record/arel/tree_manager.rb` | `activerecord/lib/arel/tree_manager.rb` | `arel-ast` |
| `lib/value_record/arel/update_manager.rb` | `activerecord/lib/arel/update_manager.rb` | `dml-write-nodes` |
| `lib/value_record/arel/visitors.rb` | `activerecord/lib/arel/visitors.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/visitors/postgresql.rb` | `activerecord/lib/arel/visitors/postgresql.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/visitors/to_sql.rb` | `activerecord/lib/arel/visitors/to_sql.rb` | `pg-visitor-binds` |
| `lib/value_record/arel/visitors/visitor.rb` | `activerecord/lib/arel/visitors/visitor.rb` | `pg-visitor-binds` |
| `lib/value_record/relation/predicate_builder.rb` | `activerecord/lib/active_record/relation/predicate_builder.rb` | `predicate-builder` |
| `lib/value_record/relation/predicate_builder/array_handler.rb` | `activerecord/lib/active_record/relation/predicate_builder/array_handler.rb` | `predicate-builder` |
| `lib/value_record/relation/predicate_builder/basic_object_handler.rb` | `activerecord/lib/active_record/relation/predicate_builder/basic_object_handler.rb` | `predicate-builder` |
| `lib/value_record/relation/predicate_builder/range_handler.rb` | `activerecord/lib/active_record/relation/predicate_builder/range_handler.rb` | `predicate-builder` |
| `lib/value_record/relation/predicate_builder/relation_handler.rb` | `activerecord/lib/active_record/relation/predicate_builder/relation_handler.rb` | `predicate-builder` |
| `lib/value_record/relation/where_clause.rb` | `activerecord/lib/active_record/relation/where_clause.rb` | `where-clause` |

### Local-only files in `lib/value_record/arel/` and `lib/value_record/relation/`

These 7 files are original ValueRecord implementations and intentionally carry no Rails attribution header:

- `lib/value_record/arel/bind_value.rb`
- `lib/value_record/arel/compiler.rb`
- `lib/value_record/arel/quoter.rb`
- `lib/value_record/arel/write_compiler.rb`
- `lib/value_record/relation/executor.rb`
- `lib/value_record/relation/finder_methods.rb`
- `lib/value_record/relation/query_combinators.rb`

## Verified path inventory

The full inventory below records both the 65 adapted source paths above and 23 additional upstream paths verified at commit `3f290b759c8e2ffe7c257951b1255740751355e4` that are not currently adapted into `lib/value_record/` (marked reference-only if unadapted).

### 1. Arel core and tree managers

- `activerecord/lib/arel.rb`
- `activerecord/lib/arel/table.rb`
- `activerecord/lib/arel/attributes/attribute.rb`
- `activerecord/lib/arel/tree_manager.rb`
- `activerecord/lib/arel/select_manager.rb`
- `activerecord/lib/arel/insert_manager.rb`
- `activerecord/lib/arel/update_manager.rb`
- `activerecord/lib/arel/delete_manager.rb`
- `activerecord/lib/arel/crud.rb` (reference-only, unadapted)
- `activerecord/lib/arel/predications.rb`
- `activerecord/lib/arel/order_predications.rb`
- `activerecord/lib/arel/alias_predication.rb`
- `activerecord/lib/arel/expressions.rb`
- `activerecord/lib/arel/factory_methods.rb`
- `activerecord/lib/arel/errors.rb`
- `activerecord/lib/arel/filter_predications.rb` (reference-only, unadapted)
- `activerecord/lib/arel/math.rb` (reference-only, unadapted)
- `activerecord/lib/arel/window_predications.rb` (reference-only, unadapted)

### 2. Arel nodes

- `activerecord/lib/arel/nodes.rb`
- Base and composite node definitions:
  - `activerecord/lib/arel/nodes/node.rb`
  - `activerecord/lib/arel/nodes/node_expression.rb`
  - `activerecord/lib/arel/nodes/binary.rb` (also defines `As`, `Between`, `GreaterThan`, `GreaterThanOrEqual`, `LessThan`, `LessThanOrEqual`, `IsDistinctFrom`, `IsNotDistinctFrom`, `NotEqual`, `NotIn`, `Assignment`, `Join`, `Union`, `UnionAll`, `Intersect`, and `Except`)
  - `activerecord/lib/arel/nodes/unary.rb` (also defines `Bin`, `Cube`, `DistinctOn`, `Group`, `GroupingElement`, `GroupingSet`, `Lateral`, `Limit`, `Lock`, `Not`, `Offset`, `On`, `OptimizerHints`, and `RollUp`)
  - `activerecord/lib/arel/nodes/nary.rb` (defines `Nary`, `And`, and `Or`)
  - `activerecord/lib/arel/nodes/terminal.rb` (defines `Distinct`)
  - `activerecord/lib/arel/nodes/true.rb`
  - `activerecord/lib/arel/nodes/false.rb`
- Statement and query structure nodes:
  - `activerecord/lib/arel/nodes/select_statement.rb`
  - `activerecord/lib/arel/nodes/select_core.rb`
  - `activerecord/lib/arel/nodes/insert_statement.rb`
  - `activerecord/lib/arel/nodes/update_statement.rb`
  - `activerecord/lib/arel/nodes/delete_statement.rb`
  - `activerecord/lib/arel/nodes/table_alias.rb`
  - `activerecord/lib/arel/nodes/join_source.rb`
  - `activerecord/lib/arel/nodes/inner_join.rb`
  - `activerecord/lib/arel/nodes/outer_join.rb`
  - `activerecord/lib/arel/nodes/full_outer_join.rb`
  - `activerecord/lib/arel/nodes/right_outer_join.rb`
  - `activerecord/lib/arel/nodes/string_join.rb`
  - `activerecord/lib/arel/nodes/leading_join.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/ordering.rb`
  - `activerecord/lib/arel/nodes/ascending.rb`
  - `activerecord/lib/arel/nodes/descending.rb`
  - `activerecord/lib/arel/nodes/with.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/cte.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/comment.rb` (reference-only, unadapted)
- Predicate, value, and expression nodes:
  - `activerecord/lib/arel/nodes/equality.rb`
  - `activerecord/lib/arel/nodes/in.rb`
  - `activerecord/lib/arel/nodes/homogeneous_in.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/grouping.rb`
  - `activerecord/lib/arel/nodes/bind_param.rb`
  - `activerecord/lib/arel/nodes/casted.rb`
  - `activerecord/lib/arel/nodes/unqualified_column.rb`
  - `activerecord/lib/arel/nodes/sql_literal.rb`
  - `activerecord/lib/arel/nodes/bound_sql_literal.rb`
  - `activerecord/lib/arel/nodes/fragments.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/values_list.rb`
  - `activerecord/lib/arel/nodes/matches.rb`
  - `activerecord/lib/arel/nodes/regexp.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/infix_operation.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/unary_operation.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/case.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/filter.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/function.rb`
  - `activerecord/lib/arel/nodes/count.rb`
  - `activerecord/lib/arel/nodes/named_function.rb`
  - `activerecord/lib/arel/nodes/extract.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/over.rb` (reference-only, unadapted)
  - `activerecord/lib/arel/nodes/window.rb` (reference-only, unadapted)

### 3. Arel visitors

- `activerecord/lib/arel/visitors.rb`
- `activerecord/lib/arel/visitors/visitor.rb`
- `activerecord/lib/arel/visitors/to_sql.rb`
- `activerecord/lib/arel/visitors/postgresql.rb`

Upstream also ships `mysql.rb`, `sqlite.rb`, and `dot.rb` under `activerecord/lib/arel/visitors/`. ValueRecord excludes them because it targets PostgreSQL only.

### 4. Arel collectors

- `activerecord/lib/arel/collectors/sql_string.rb`
- `activerecord/lib/arel/collectors/bind.rb`
- `activerecord/lib/arel/collectors/substitute_binds.rb` (reference-only, unadapted)
- `activerecord/lib/arel/collectors/composite.rb`
- `activerecord/lib/arel/collectors/plain_string.rb`

### 5. Active Record clauses and predicate handlers

- `activerecord/lib/active_record/relation/where_clause.rb`
- `activerecord/lib/active_record/relation/from_clause.rb` (reference-only, unadapted)
- `activerecord/lib/active_record/relation/query_attribute.rb` (reference-only, unadapted)
- `activerecord/lib/active_record/relation/predicate_builder.rb`
- `activerecord/lib/active_record/relation/predicate_builder/array_handler.rb`
- `activerecord/lib/active_record/relation/predicate_builder/basic_object_handler.rb`
- `activerecord/lib/active_record/relation/predicate_builder/range_handler.rb`
- `activerecord/lib/active_record/relation/predicate_builder/relation_handler.rb`
- `activerecord/lib/active_record/relation/predicate_builder/association_query_value.rb` (reference-only, unadapted)
- `activerecord/lib/active_record/relation/predicate_builder/polymorphic_array_value.rb` (reference-only, unadapted)

### 6. Upstream test suites

Reference test files verified at commit `3f290b759c8e2ffe7c257951b1255740751355e4`:

- Arel visitors and dispatch:
  - `activerecord/test/cases/arel/visitors/postgres_test.rb`
  - `activerecord/test/cases/arel/visitors/to_sql_test.rb`
  - `activerecord/test/cases/arel/visitors/dispatch_contamination_test.rb`
- Arel core, managers, attributes, and collectors:
  - `activerecord/test/cases/arel/table_test.rb`
  - `activerecord/test/cases/arel/select_manager_test.rb`
  - `activerecord/test/cases/arel/insert_manager_test.rb`
  - `activerecord/test/cases/arel/update_manager_test.rb`
  - `activerecord/test/cases/arel/delete_manager_test.rb`
  - `activerecord/test/cases/arel/crud_test.rb`
  - `activerecord/test/cases/arel/factory_methods_test.rb`
  - `activerecord/test/cases/arel/attributes_test.rb`
  - `activerecord/test/cases/arel/attributes/attribute_test.rb`
  - `activerecord/test/cases/arel/attributes/math_test.rb`
  - `activerecord/test/cases/arel/collectors/sql_string_test.rb`
  - `activerecord/test/cases/arel/collectors/bind_test.rb`
  - `activerecord/test/cases/arel/collectors/substitute_bind_collector_test.rb`
  - `activerecord/test/cases/arel/collectors/composite_test.rb`
  - `activerecord/test/cases/arel/helper.rb`
  - `activerecord/test/cases/arel/support/fake_record.rb`
- Arel nodes:
  - `activerecord/test/cases/arel/nodes_test.rb`
  - `activerecord/test/cases/arel/nodes/node_test.rb`
  - `activerecord/test/cases/arel/nodes/binary_test.rb`
  - `activerecord/test/cases/arel/nodes/equality_test.rb`
  - `activerecord/test/cases/arel/nodes/and_test.rb`
  - `activerecord/test/cases/arel/nodes/or_test.rb`
  - `activerecord/test/cases/arel/nodes/not_test.rb`
  - `activerecord/test/cases/arel/nodes/grouping_test.rb`
  - `activerecord/test/cases/arel/nodes/homogeneous_in_test.rb`
  - `activerecord/test/cases/arel/nodes/bind_param_test.rb`
  - `activerecord/test/cases/arel/nodes/casted_test.rb`
  - `activerecord/test/cases/arel/nodes/sql_literal_test.rb`
  - `activerecord/test/cases/arel/nodes/bound_sql_literal_test.rb`
  - `activerecord/test/cases/arel/nodes/select_statement_test.rb`
  - `activerecord/test/cases/arel/nodes/select_core_test.rb`
  - `activerecord/test/cases/arel/nodes/insert_statement_test.rb`
  - `activerecord/test/cases/arel/nodes/update_statement_test.rb`
  - `activerecord/test/cases/arel/nodes/delete_statement_test.rb`
  - `activerecord/test/cases/arel/nodes/table_alias_test.rb`
  - `activerecord/test/cases/arel/nodes/ascending_test.rb`
  - `activerecord/test/cases/arel/nodes/descending_test.rb`
  - `activerecord/test/cases/arel/nodes/as_test.rb`
  - `activerecord/test/cases/arel/nodes/count_test.rb`
  - `activerecord/test/cases/arel/nodes/distinct_test.rb`
  - `activerecord/test/cases/arel/nodes/named_function_test.rb`
  - `activerecord/test/cases/arel/nodes/true_test.rb`
  - `activerecord/test/cases/arel/nodes/false_test.rb`
- Active Record relation clauses and predicate building:
  - `activerecord/test/cases/relation/where_clause_test.rb`
  - `activerecord/test/cases/relation/predicate_builder_test.rb`
  - `activerecord/test/cases/relation/where_test.rb`
  - `activerecord/test/cases/relation/where_chain_test.rb`
  - `activerecord/test/cases/relation/and_test.rb`
  - `activerecord/test/cases/relation/or_test.rb`
  - `activerecord/test/cases/relation/order_test.rb`
  - `activerecord/test/cases/relation/select_test.rb`
  - `activerecord/test/cases/relation/merging_test.rb`
  - `activerecord/test/cases/relation/structural_compatibility_test.rb`
  - `activerecord/test/cases/relation/with_test.rb`

## Root directory mapping

| Upstream root | Local target |
| --- | --- |
| `activerecord/lib/arel/...` | `lib/value_record/arel/...` |
| `activerecord/lib/active_record/relation/...` | `lib/value_record/relation/...` |

## Local change boundaries

Keep adapted files close to upstream behavior so bug fixes can be diffed against `rails/rails@3f290b759c8e2ffe7c257951b1255740751355e4`. Limit local edits to these five boundaries:

1. **Isolated namespace.** Place all adapted constants under `ValueRecord::Arel` and `ValueRecord::Relation`. Never define top-level `::Arel` or `::ActiveRecord`, and never monkey-patch Ruby core classes.
2. **Explicit compiler and schema context.** Remove implicit `Arel::Table.engine` and Active Record connection globals. Pass compiler, quoting, and schema metadata explicitly into visitors and predicate builders.
3. **Visitor dispatch for local node classes.** Update visitor method lookup so `ValueRecord::Arel::Visitors::Visitor` resolves `ValueRecord::Arel::Nodes::*` class names cleanly without colliding with or expecting top-level `Arel::Nodes::*`.
4. **Pure Ruby without Active Support.** Replace Active Support core extensions (`blank?`, `present?`, `delegate`, `cattr_accessor`, `Array.wrap`, `Array#extract!`, `Hash#stringify_keys`, `deep_dup`) and `ActiveModel::Attribute` inheritance with plain Ruby implementations.
5. **PostgreSQL dialect only.** Generate PostgreSQL SQL with numbered positional parameters (`$1, $2, ...`) and drop MySQL, SQLite, and DOT visitors.

## Required adapted-file header

Every file adapted from Rails must open with this exact header format:

```ruby
# frozen_string_literal: true
#
# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/<exact/path.rb>
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: <concise summary of adaptations>
```

## Traceability examples

Given any adapted file or ported test, trace directly back to the pinned commit:

- **Adapted source file:** `lib/value_record/arel/visitors/postgresql.rb`
  - Upstream source path: `activerecord/lib/arel/visitors/postgresql.rb`
  - Pinned blob URL: `https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/lib/arel/visitors/postgresql.rb`
- **Upstream test file:** `activerecord/test/cases/arel/visitors/postgres_test.rb`
  - Pinned blob URL: `https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/test/cases/arel/visitors/postgres_test.rb`
- **Adapted relation source and test pair:** `lib/value_record/relation/where_clause.rb`
  - Upstream source path: `activerecord/lib/active_record/relation/where_clause.rb`
  - Pinned source URL: `https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/lib/active_record/relation/where_clause.rb`
  - Upstream test path: `activerecord/test/cases/relation/where_clause_test.rb`
  - Pinned test URL: `https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/test/cases/relation/where_clause_test.rb`
