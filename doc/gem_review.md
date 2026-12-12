# ValueRecord 0.1.0 pre-release review

## Package

`mise x ruby@3.4.13 -- gem build value_record.gemspec` built `value_record-0.1.0.gem` with zero RubyGems warnings.
The archive contained exactly 128 files. It included 125 `lib/**/*.rb` files, `README.md`, `LICENSE.txt`, and `THIRD_PARTY_NOTICES.md`.

The audit found no matches for `spec/`, `reference/`, `gemfiles/`, `benchmarks/`, `doc/`, `.github/`, `.git*`, `Gemfile*`, `Rakefile`, `.env*`, `*.pem`, `*.key`, `*secret*`, and `*.gem`.
The content scan found no hardcoded database credentials or Slip task IDs.

The gem declares the MIT license. The archive includes the ValueRecord MIT license and the Rails MIT notice for Active Record and Arel.
The notice identifies Rails `v8.1.4.1` at commit `3f290b759c8e2ffe7c257951b1255740751355e4`.

## Runtime

| Direct dependency | Requirement | Local version | Further runtime dependencies |
| --- | --- | --- | --- |
| `bigdecimal` | `>= 3.1, < 5.0` | 4.1.3 | None |
| `pg` | `>= 1.5, < 2.0` (equivalent to `~> 1.5`) | 1.7.1 | None |

A fresh Ruby process used the unpacked library and the two runtime dependencies without Bundler or the project load path.
Loading ValueRecord left `PG` undefined. No Rails, Active Record, Active Model, Active Support, Arel, or Sequel gem loaded during the run.

The live PostgreSQL test created temporary tables and checked creation, lookup, chained `with` calls, and a partial `update!`.
A reverted edit ran zero SQL statements. The test also verified projections, joins, `includes`, `AssociationNotLoadedError`, `pluck`, `count`, rollback, and `delete!`.

## Public instance methods

With the same ten fields, `ValueRecord::Record` supported every public `::Data` method and added exactly seven methods.

- `association`, `association_loaded?`, `loaded_associations`
- `changed?`, `changes`
- `new_record?`, `persisted?`

The comparison found zero missing methods and zero instance methods for persistence, callbacks, validation, or queries.

## Verification

Local checks used Ruby 3.4.13 and PostgreSQL 17.12.

| Command | Local result |
| --- | --- |
| `bundle check` | All dependencies satisfied |
| `bundle exec rake` | Syntax and StandardRB passed. 894 examples passed. All 38 isolation examples passed. |
| `bundle exec rspec spec/gem_package_review_spec.rb` | 7 examples passed |
| `bundle exec rspec reference/spec` | 149 examples passed |

The CI workflow specifies Ruby 3.2 and 3.4 with PostgreSQL 17. The separate Rails comparison job uses Ruby 3.4 with PostgreSQL 17.

## Release status

The local review passed. Publishing to RubyGems and creating release tags require a separate request.
