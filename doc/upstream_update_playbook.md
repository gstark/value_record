# Selective upstream update playbook

This playbook defines the manual process for inspecting Ruby on Rails Active Record and Arel changes, deciding which hunks apply to ValueRecord, porting accepted fixes in isolation, and proving attribution and zero dependency drift.

## Explicit non-goal

ValueRecord has no automatic Rails synchronization. Do not add a vendoring bot, a scheduled mirror workflow, or any runtime dependency on `rails`, `activerecord`, `activemodel`, `activesupport`, or `sequel`. Every upstream change enters ValueRecord only after a human inspects the diff, classifies the hunk, ports it in plain Ruby, and verifies it against PostgreSQL and the full test suite.

## Step 1: Run a scoped upstream diff

Work from a read-only local checkout of `https://github.com/rails/rails` containing both the recorded baseline commit (`3f290b759c8e2ffe7c257951b1255740751355e4`, tag `v8.1.4.1`) and the candidate target ref (for example `v8.1.x` or a specific commit SHA).

Extract the exact tracked upstream `activerecord/lib/...` paths directly from `doc/upstream_sources.md` so the diff never pulls in unrelated Active Record subsystems such as callbacks, migrations, ActiveModel validations, dirty tracking, connection pooling, or ActiveSupport core extensions.

```bash
RAILS_DIR="/path/to/rails"
BASELINE="3f290b759c8e2ffe7c257951b1255740751355e4"
TARGET="v8.1.x"

# Collect the 65 adapted upstream source paths from doc/upstream_sources.md
mapfile -t TRACKED_LIB < <(
  sed -n 's/^| `lib\/value_record\/[^`]*` | `\(activerecord\/lib\/[^`]*\)` |.*/\1/p' doc/upstream_sources.md
)

# Collect tracked upstream test paths listed in doc/upstream_sources.md
mapfile -t TRACKED_TEST < <(
  sed -n 's/^.*`\(activerecord\/test\/cases\/[^`]*\.rb\)`.*/\1/p' doc/upstream_sources.md | sort -u
)

# 1. Inspect commit history limited to tracked source paths
git -C "$RAILS_DIR" log --oneline --no-merges "${BASELINE}..${TARGET}" -- "${TRACKED_LIB[@]}"

# 2. Review changed-file summary across tracked source and test paths
git -C "$RAILS_DIR" diff --stat "${BASELINE}..${TARGET}" -- "${TRACKED_LIB[@]}" "${TRACKED_TEST[@]}"

# 3. Read the exact hunks for candidate source files
git -C "$RAILS_DIR" diff "${BASELINE}..${TARGET}" -- "${TRACKED_LIB[@]}"
```

This path filter excludes `activesupport/`, `activemodel/`, `railties/`, `activerecord/lib/arel/visitors/{mysql,sqlite,dot}.rb`, migrations, callbacks, dirty tracking, and Active Record persistence internals by construction.

## Step 2: Classify every upstream commit or hunk

Assign every commit or diff hunk to one feature area before writing any code. Keep the local adaptation boundaries in `doc/upstream_sources.md` intact.

| Feature area | Local files | Accept criteria | Reject criteria (`out-of-scope / rejected`) |
| --- | --- | --- | --- |
| `arel-ast` | `lib/value_record/arel.rb`, `table.rb`, `select_manager.rb`, `predications.rb`, `nodes/*.rb` (39 files) | Bug fixes in SELECT AST construction, predicate node equality/inversion, join/ordering nodes, and pure-Ruby immutability fixes. | Implicit `Arel::Table.engine` lookups, ActiveSupport helpers (`blank?`, `delegate`, `deep_dup`), unadapted node families (`Regexp`, `Cube`, `GroupingSet`, `RollUp`, `InfixOperation`, `Window`, `Cte`) unless explicitly adopted with specs. |
| `dml-write-nodes` | `insert_manager.rb`, `update_manager.rb`, `delete_manager.rb`, `nodes/{insert,update,delete}_statement.rb`, `values_list.rb`, `unqualified_column.rb` (8 files) | Bug fixes in INSERT/UPDATE/DELETE AST construction, assignment ordering, and column/value quoting. | MySQL/SQLite write workarounds, mutable model dirty-tracking hooks, or ActiveRecord callback coupling. |
| `pg-visitor-binds` | `lib/value_record/arel/visitors/**`, `collectors/**`, `nodes/{bind_param,casted}.rb` (10 files) | PostgreSQL SQL generation fixes (`ILIKE`/`LIKE`/`ESCAPE`, `IS [NOT] DISTINCT FROM`, `DISTINCT ON`, subqueries), `$1..$N` bind numbering fixes, quoting edge cases. | Non-PostgreSQL visitors (`mysql.rb`, `sqlite.rb`, `dot.rb`), global connection calls (`Table.engine.lease_connection`), or unparameterized value interpolation. |
| `bound-sql` | `lib/value_record/arel/nodes/bound_sql_literal.rb`, `sql_literal.rb` (2 files) | Placeholder scanning fixes (`?`, `:name`), PostgreSQL quoting/comment handling, bind-count validation, and equality/hashing fixes. | Raw SQL interpolation (`%s`, `#{}`), statement separators, or weakening `SqlExpression` safety checks. |
| `where-clause` | `lib/value_record/relation/where_clause.rb` (1 file) | Fixes to `+`, `-`, `|`, `or`, `merge`, `except`, grouped NOR `invert`, `ast`, `to_h`, or `contradiction?`. | Mutable in-place array edits, ActiveSupport `Array#extract!` / `blank?`, or `ActiveRecord::Relation` coupling. |
| `predicate-builder` | `lib/value_record/relation/predicate_builder.rb`, `predicate_builder/{array,basic_object,range,relation}_handler.rb` (5 files) | Edge-case fixes for empty arrays, NULL handling, inclusive/exclusive/infinite ranges, subquery projections, and non-mutating input hashes. | Mutable class-level global handlers (`Model.predicate_builder`), polymorphic/STI Active Record reflection, `StrongParameters`, or implicit string-to-integer truncation that violates ValueRecord strict codecs. |
| `out-of-scope / rejected` | None | Never ported. Record the commit SHA or hunk and the rejection reason in the update trace. | Callbacks, migrations, ActiveModel validations, dirty tracking, ActiveSupport core extensions, non-PostgreSQL adapters, raw SQL injection paths, mutable record assumptions. |

## Step 3: Port in isolation and preserve attribution

For each accepted hunk:

1. **Port in pure Ruby.** Keep all constants under `ValueRecord::Arel` and `ValueRecord::Relation`. Replace any ActiveSupport method with plain Ruby. Keep objects frozen and pass quoters, compilers, and schema metadata explicitly.
2. **Maintain MIT headers.** Verify every modified adapted file still starts with `# frozen_string_literal: true` followed by the four attribution lines (`# Adapted from Ruby on Rails ...`, `# Source: activerecord/lib/...`, `# License: MIT (see THIRD_PARTY_NOTICES.md)`, `# Local changes: ...`). If a new upstream file is adapted, add it to the adapted file map in `doc/upstream_sources.md`.
3. **Update baseline pins when advancing.** When moving the pinned Rails release forward, update the tag, tag SHA, and commit SHA in `doc/upstream_sources.md`, `THIRD_PARTY_NOTICES.md`, and the headers of updated adapted files. Keep the Rails and Arel MIT copyright text in `THIRD_PARTY_NOTICES.md` intact.
4. **Add traceable regression specs.** Port the matching upstream test case into `spec/` (pure unit assertions plus live PostgreSQL assertions where SQL semantics matter), referencing the upstream test file path so reviewers can trace it back to Rails.
5. **Follow project Ruby standards.** Use `# frozen_string_literal: true`, alphabetical `require` statements, no `require_relative`, local variables over `let`, zero `ruby -wc` warnings, and clean `bundle exec standardrb`.

## Step 4: Run mandatory verification gates

Always run against an isolated temporary PostgreSQL database and drop it on exit:

```bash
TMPDB="value_record_test_upstream_verify"
trap 'VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@4.0.10 -- ruby -Ispec -rsupport/test_database -e "TestSupport::TestDatabase.drop!"' EXIT

# 1. Syntax (-wc), StandardRB lint, full RSpec suite, and fresh-process isolation checks
VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@4.0.10 -- bundle exec rake

# 2. Differential parity against Active Record 8.1.4.1 in an isolated bundle
VALUE_RECORD_TEST_DB="$TMPDB" mise x ruby@4.0.10 -- bundle exec rspec reference/spec

# 3. Gem build, packaged notice check, and runtime dependency allowlist (bigdecimal, pg only)
mise x ruby@4.0.10 -- gem build value_record.gemspec && rm -f value_record-*.gem

# 4. Whitespace and diff hygiene
git diff --check
```

If an upstream Rails checkout is present locally, you can also set `VALUE_RECORD_UPSTREAM_RAILS_DIR=/path/to/rails` when running `spec/upstream_update_rehearsal_spec.rb` to verify every mapped and inventoried `activerecord/` path in `doc/upstream_sources.md` exists on disk.

## Completed rehearsal trace

This rehearsal exercised the playbook end-to-end against the pinned Rails `v8.1.4.1` baseline (`3f290b759c8e2ffe7c257951b1255740751355e4`) using the read-only cached upstream test tree and the installed `activerecord-8.1.4.1` gem source. No runtime code or dependencies were changed.

### 1. Source map audit

Audited every file under `lib/value_record/` carrying a Rails or Arel MIT attribution header against `activerecord-8.1.4.1` and `doc/upstream_sources.md`:

- **65 adapted files** verified across six feature areas (`arel-ast`: 39, `dml-write-nodes`: 8, `pg-visitor-binds`: 10, `bound-sql`: 2, `where-clause`: 1, `predicate-builder`: 5). Every `# Source:` header exists in `activerecord-8.1.4.1`, carries the pinned commit `3f290b759c8e2ffe7c257951b1255740751355e4` and MIT notice, and is now mapped 1-to-1 in `doc/upstream_sources.md`.
- **7 local-only files** under `lib/value_record/arel/` and `lib/value_record/relation/` (`bind_value.rb`, `compiler.rb`, `quoter.rb`, `write_compiler.rb`, `executor.rb`, `finder_methods.rb`, `query_combinators.rb`) confirmed free of Rails attribution headers.
- **23 reference-only upstream paths** verified on disk at `v8.1.4.1` and marked unadapted in `doc/upstream_sources.md`.

### 2. Rehearsed upstream test clusters and triage decisions

#### Cluster A: `where-clause`

- **Upstream source:** `activerecord/lib/active_record/relation/where_clause.rb` -> `lib/value_record/relation/where_clause.rb`
- **Upstream test file:** `activerecord/test/cases/relation/where_clause_test.rb`
- **Accepted and ported to `spec/upstream_update_rehearsal_spec.rb`:**
  - `+` associativity, non-commutativity, and `WhereClause.empty` identity (upstream lines 17-30).
  - `merge` with `or`/`and` preserving grouped `SqlLiteral` nodes and attributes (upstream lines 77-102).
  - `except` jumping over multi-column `OR` clauses with interleaved bind parameters while removing matching single-column predicates (upstream lines 163-174), plus live PostgreSQL execution confirming `(active AND (first_name = 'Sam' OR last_name = 'Kim'))` survives `except(:company_id, :first_name)`.
  - `ast` discarding empty `Arel.sql("")` literals alongside non-empty predicates (upstream lines 203-208).
  - `or` hoisting an identical `OR` branch as a common predicate (upstream lines 246-257).
  - `WhereClause` hash-key equality with `Hash.new(0)` (upstream lines 275-286).
- **Rejected (`out-of-scope / rejected`):**
  - `cases/helper` and `ActiveRecord::TestCase` inheritance (replaced with plain RSpec).
  - Implicit `expected_ast.to_sql` call via `Arel::Table.engine` (upstream line 218; replaced with explicit `ValueRecord::Arel::Compiler` and `Visitors::PostgreSQL`).

#### Cluster B: `pg-visitor-binds`

- **Upstream source:** `activerecord/lib/arel/visitors/postgresql.rb` -> `lib/value_record/arel/visitors/postgresql.rb`
- **Upstream test file:** `activerecord/test/cases/arel/visitors/postgres_test.rb`
- **Accepted and ported to `spec/upstream_update_rehearsal_spec.rb`:**
  - `Nodes::Matches` and `Nodes::DoesNotMatch`: default case-insensitive `ILIKE`/`NOT ILIKE`, case-sensitive `LIKE`/`NOT LIKE`, custom `ESCAPE '!'`, and subquery `IN (SELECT ... WHERE ... ILIKE/NOT ILIKE ...)` (upstream lines 69-135).
  - `Nodes::IsNotDistinctFrom` and `Nodes::IsDistinctFrom`: literal strings, column-to-column comparisons, and `Nodes.build_quoted(nil, ...)` compiling to `NULL` (upstream lines 280-317).
  - Live PostgreSQL execution verifying custom `ESCAPE '!'` matching a literal `%` value in a rolled-back transaction, case-sensitive `LIKE` vs case-insensitive `ILIKE`, and `IS [NOT] DISTINCT FROM` handling `NULL` rows on `users.email`.
- **Rejected (`out-of-scope / rejected`):**
  - `Table.engine.lease_connection` test setup (upstream line 9): global connection state is outside ValueRecord's boundary.
  - `LATERAL` subqueries (upstream lines 55-67): `SelectManager#lateral` is not adapted in ValueRecord.
  - `Nodes::Regexp` and `Nodes::NotRegexp` (upstream lines 137-190): `activerecord/lib/arel/nodes/regexp.rb` is unadapted.
  - `Nodes::Cube`, `Nodes::GroupingSet`, and `Nodes::RollUp` (upstream lines 202-278): OLAP grouping-set visitor methods are unadapted.
  - `Nodes::InfixOperation` `Contains` (`@>`) and `Overlaps` (`&&`) (upstream lines 319-333): `activerecord/lib/arel/nodes/infix_operation.rb` is unadapted.

#### Cluster C: `predicate-builder`

- **Upstream source:** `activerecord/lib/active_record/relation/predicate_builder.rb` -> `lib/value_record/relation/predicate_builder.rb`
- **Upstream test file:** `activerecord/test/cases/relation/predicate_builder_test.rb`
- **Accepted and ported to `spec/upstream_update_rehearsal_spec.rb`:**
  - `test_does_not_mutate` (upstream lines 40-44): verified caller condition hashes remain untouched after `Relation#where` execution against live PostgreSQL fixtures.
- **Rejected (`out-of-scope / rejected`):**
  - `Topic.predicate_builder` class-level global mutation and `Topic.class_eval { @predicate_builder = nil }` teardown (upstream lines 8-16): rejected because ValueRecord avoids mutable global model state.
  - Dynamic `Reply.belongs_to :regexp_topic, -> { ... }` with `references(Arel.sql(...))` (upstream lines 26-30): rejected because ValueRecord forbids runtime association mutation and unguarded raw SQL strings.
  - `Arel::Nodes::InfixOperation` handler example (upstream line 10): rejected because `infix_operation.rb` is unadapted.

### 3. Verification results

| Gate | Command | Result |
| --- | --- | --- |
| Syntax and lint | `bundle exec rake syntax lint` | Passed (zero `ruby -wc` warnings, zero StandardRB offenses) |
| Main test suite (including attribution and rehearsal specs) | `bundle exec rake spec` | Passed (706 examples, 0 failures; 17 examples in `spec/upstream_attribution_spec.rb` and `spec/upstream_update_rehearsal_spec.rb`) |
| Fresh-process isolation suite | `bundle exec rake isolation` | Passed (31 examples, 0 failures; no `rails`, `activerecord`, `activemodel`, `activesupport`, `sequel`, or `::Arel` leaked) |
| Reference differential suite against Active Record `8.1.4.1` | `bundle exec rspec reference/spec` | Passed (67 examples, 0 failures) |
| Gem packaging and dependency allowlist | `gem build value_record.gemspec` | Built `value_record-0.1.0.gem`; packaged `THIRD_PARTY_NOTICES.md` and `LICENSE.txt`; excluded `doc/`, `spec/`, `reference/`, `gemfiles/`; runtime dependencies strictly `["bigdecimal", "pg"]` |
