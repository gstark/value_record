# frozen_string_literal: true

require "bundler"
require "rubygems/package"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "tempfile"
require "value_record"
require "value_record/relation/where_clause"

RSpec.describe "Selective upstream update rehearsal" do
  def compile_sql(node)
    visitor = ValueRecord::Arel::Visitors::PostgreSQL.new(ValueRecord::Arel::Quoter.new)
    visitor.accept(node, ValueRecord::Arel::Collectors::SQLString.new).value
  end

  describe "ported upstream WhereClause regressions (activerecord/test/cases/relation/where_clause_test.rb)" do
    it "keeps + associative, non-commutative, and identity-preserving with WhereClause.empty" do
      table = ValueRecord::Arel::Table.new("table")
      a = ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("a")])
      b = ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("b")])
      c = ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("c")])
      single = ValueRecord::Relation::WhereClause.new([table["id"].eq(ValueRecord::Arel::Nodes::BindParam.new(1))])

      expect(a + (b + c)).to eq((a + b) + c)
      expect(a + b).not_to eq(b + a)
      expect(single + ValueRecord::Relation::WhereClause.empty).to eq(single)
    end

    it "merges OR/AND combinations while preserving grouped SQL literals and attributes" do
      table = ValueRecord::Arel::Table.new("table")
      grouped_literal = ValueRecord::Arel::Nodes::Grouping.new(ValueRecord::Arel.sql("foo = bar"))
      left = ValueRecord::Relation::WhereClause.new([table["id"].eq(1), grouped_literal])
      right = (left + ValueRecord::Relation::WhereClause.new([table["attr_1"].eq("val_1")]))
        .or(ValueRecord::Relation::WhereClause.new([table["attr_2"].eq("val_2")]))

      expected = ValueRecord::Relation::WhereClause.new([
        table["id"].eq(1),
        grouped_literal,
        ValueRecord::Arel::Nodes::Grouping.new(
          ValueRecord::Arel::Nodes::Or.new([
            ValueRecord::Arel::Nodes::And.new([
              table["id"].eq(1),
              grouped_literal,
              table["attr_1"].eq("val_1")
            ]),
            table["attr_2"].eq("val_2")
          ])
        )
      ])

      expect(left.merge(right)).to eq(expected)
    end

    it "jumps over multi-column OR clauses when calling except on interleaved bound predicates" do
      table = ValueRecord::Arel::Table.new("table")
      clauses = (0..9).map do |index|
        bind = ValueRecord::Arel::Nodes::BindParam.new(index)
        ValueRecord::Relation::WhereClause.new([table["id#{index}"].eq(bind)])
      end

      combined = clauses[0] + clauses[1] + clauses[2].or(clauses[3]) + clauses[4] +
        clauses[5] + clauses[6].or(clauses[7]) + clauses[8] + clauses[9]
      expected = clauses[0] + clauses[2].or(clauses[3]) + clauses[5] + clauses[6].or(clauses[7]) + clauses[9]

      expect(combined.except("id1", "id2", "id4", "id7", "id8")).to eq(expected)
    end

    it "discards empty SqlLiteral entries in ast, hoists identical OR branches, and supports hash keys" do
      table = ValueRecord::Arel::Table.new("table")
      base = ValueRecord::Relation::WhereClause.new([table["id"].in([1, 2, 3])])
      with_empty = ValueRecord::Relation::WhereClause.new([table["id"].in([1, 2, 3]), ValueRecord::Arel.sql("")])
      expect(with_empty.ast).to eq(base.ast)

      common_or = ValueRecord::Relation::WhereClause.new([table["name"].eq(ValueRecord::Arel::Nodes::BindParam.new("Sean"))])
        .or(ValueRecord::Relation::WhereClause.new([table["hair_color"].eq(ValueRecord::Arel::Nodes::BindParam.new("black"))]))
      left = common_or + ValueRecord::Relation::WhereClause.new([table["id"].eq(ValueRecord::Arel::Nodes::BindParam.new(1))])
      right = common_or + ValueRecord::Relation::WhereClause.new([table["foo"].eq(ValueRecord::Arel::Nodes::BindParam.new("bar"))])
      expected_or = common_or +
        ValueRecord::Relation::WhereClause.new([table["id"].eq(ValueRecord::Arel::Nodes::BindParam.new(1))])
          .or(ValueRecord::Relation::WhereClause.new([table["foo"].eq(ValueRecord::Arel::Nodes::BindParam.new("bar"))]))
      expect(left.or(right)).to eq(expected_or)

      counts = Hash.new(0)
      counts[ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("a")])] += 1
      counts[ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("a")])] += 1
      counts[ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("b")])] += 1
      expect(counts).to eq(
        ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("a")]) => 2,
        ValueRecord::Relation::WhereClause.new([ValueRecord::Arel.sql("b")]) => 1
      )
    end
  end

  describe "ported upstream PostgreSQL visitor regressions (activerecord/test/cases/arel/visitors/postgres_test.rb)" do
    it "compiles Matches and DoesNotMatch with ILIKE, case-sensitive LIKE, custom ESCAPE, and subqueries" do
      table = ValueRecord::Arel::Table.new(:users)
      attr = table[:id]

      matches = table[:name].matches("foo%")
      expect(matches).to be_a(ValueRecord::Arel::Nodes::Matches)
      expect(matches.case_sensitive).to be(false)
      expect(compile_sql(matches)).to eq(%("users"."name" ILIKE 'foo%'))

      sensitive = table[:name].matches("foo%", nil, true)
      expect(sensitive.case_sensitive).to be(true)
      expect(compile_sql(sensitive)).to eq(%("users"."name" LIKE 'foo%'))

      escaped = table[:name].matches("foo!%", "!")
      expect(compile_sql(escaped)).to eq(%("users"."name" ILIKE 'foo!%' ESCAPE '!'))

      match_subquery = table.project(:id).where(table[:name].matches("foo%"))
      expect(compile_sql(attr.in(match_subquery))).to eq(
        %("users"."id" IN (SELECT id FROM "users" WHERE "users"."name" ILIKE 'foo%'))
      )

      does_not_match = table[:name].does_not_match("foo%")
      expect(does_not_match).to be_a(ValueRecord::Arel::Nodes::DoesNotMatch)
      expect(does_not_match.case_sensitive).to be(false)
      expect(compile_sql(does_not_match)).to eq(%("users"."name" NOT ILIKE 'foo%'))

      sensitive_not = table[:name].does_not_match("foo%", nil, true)
      expect(sensitive_not.case_sensitive).to be(true)
      expect(compile_sql(sensitive_not)).to eq(%("users"."name" NOT LIKE 'foo%'))

      escaped_not = table[:name].does_not_match("foo!%", "!")
      expect(compile_sql(escaped_not)).to eq(%("users"."name" NOT ILIKE 'foo!%' ESCAPE '!'))

      not_match_subquery = table.project(:id).where(table[:name].does_not_match("foo%"))
      expect(compile_sql(attr.in(not_match_subquery))).to eq(
        %("users"."id" IN (SELECT id FROM "users" WHERE "users"."name" NOT ILIKE 'foo%'))
      )
    end

    it "compiles IsDistinctFrom and IsNotDistinctFrom for literals, columns, and quoted nil" do
      table = ValueRecord::Arel::Table.new(:users)

      expect(compile_sql(table[:name].is_not_distinct_from("Aaron Patterson"))).to eq(
        %("users"."name" IS NOT DISTINCT FROM 'Aaron Patterson')
      )
      expect(compile_sql(table[:first_name].is_not_distinct_from(table[:last_name]))).to eq(
        %("users"."first_name" IS NOT DISTINCT FROM "users"."last_name")
      )
      expect(compile_sql(table[:first_name].is_distinct_from(table[:last_name]))).to eq(
        %("users"."first_name" IS DISTINCT FROM "users"."last_name")
      )

      quoted_nil = ValueRecord::Arel::Nodes.build_quoted(nil, table[:active])
      expect(compile_sql(ValueRecord::Arel::Nodes::IsNotDistinctFrom.new(table[:name], quoted_nil))).to eq(
        %("users"."name" IS NOT DISTINCT FROM NULL)
      )
      expect(compile_sql(ValueRecord::Arel::Nodes::IsDistinctFrom.new(table[:name], quoted_nil))).to eq(
        %("users"."name" IS DISTINCT FROM NULL)
      )
    end
  end

  describe "live PostgreSQL execution of ported regressions" do
    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec("BEGIN")
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    def query_user_ids(where_ast)
      users = ValueRecord::Arel::Table.new(:users)
      select = users.project(users[:id]).where(where_ast).order(users[:id].asc)
      compiled = ValueRecord::Arel::Compiler.compile(select)
      @adapter.execute(compiled.sql, compiled.binds).rows.map(&:first)
    end

    it "executes ILIKE/LIKE with custom ESCAPE and IS [NOT] DISTINCT FROM with NULL rows on PostgreSQL" do
      users = ValueRecord::Arel::Table.new(:users)
      @adapter.execute("UPDATE users SET bio = '100% pure' WHERE id = 42")

      escaped_bind = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("100!% %"))
      expect(query_user_ids(users[:bio].matches(escaped_bind, "!"))).to eq([42])
      expect(query_user_ids(users[:bio].does_not_match(escaped_bind, "!"))).to eq([44, 45])

      case_insensitive = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("alex"))
      expect(query_user_ids(users[:first_name].matches(case_insensitive))).to eq([43, 44])
      expect(query_user_ids(users[:first_name].matches(case_insensitive, nil, true))).to eq([])

      expect(query_user_ids(users[:email].is_not_distinct_from(nil))).to eq([45])
      alex_email = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("alex@example.com"))
      expect(query_user_ids(users[:email].is_distinct_from(alex_email))).to eq([42, 44, 45, 46])
    end

    it "executes WhereClause or/except combinations and keeps PredicateBuilder input hashes unmutated" do
      users = ValueRecord::Arel::Table.new(:users)
      active = ValueRecord::Relation::WhereClause.new([
        users[:active].eq(ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(true)))
      ])
      sam = ValueRecord::Relation::WhereClause.new([
        users[:first_name].eq(ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("Sam")))
      ])
      jo_last_name = ValueRecord::Relation::WhereClause.new([
        users[:last_name].eq(ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap("Kim")))
      ])
      company_one = ValueRecord::Relation::WhereClause.new([
        users[:company_id].eq(ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.wrap(1)))
      ])

      combined = (active + sam).or(active + jo_last_name) + company_one
      without_company = combined.except(:company_id, :first_name)
      expect(query_user_ids(combined.ast)).to eq([42])
      expect(query_user_ids(without_company.ast)).to eq([42, 46])

      user_model = Class.new(ValueRecord::Record)
      user_model.extend(ValueRecord::Querying)
      user_model.table_name = "users"
      user_model.adapter = @adapter

      defaults = {:first_name => "Alex", "active" => true}
      expect(user_model.where(defaults).order(:id).to_a.map(&:id)).to eq([43])
      expect(defaults).to eq(:first_name => "Alex", "active" => true)
    end
  end

  describe "source map, playbook, attribution, and zero dependency drift" do
    def repo_root
      File.expand_path("..", __dir__)
    end

    it "maps every Rails-attributed file in doc/upstream_sources.md to valid activerecord paths" do
      sources_doc = File.read(File.join(repo_root, "doc/upstream_sources.md"))
      attributed_files = Dir.glob(File.join(repo_root, "lib/**/*.rb")).sort.filter_map do |full_path|
        next unless File.read(full_path).include?("Adapted from Ruby on Rails")

        full_path.delete_prefix("#{repo_root}/")
      end

      mapped_rows = sources_doc.scan(%r{^\|\s*`(lib/value_record/[^`]+\.rb)`\s*\|\s*`(activerecord/lib/[^`]+\.rb)`\s*\|\s*`([^`]+)`\s*\|})
      mapped_paths = mapped_rows.to_h { |local_path, upstream_path, _area| [local_path, upstream_path] }

      expect(mapped_paths.keys.sort).to eq(attributed_files)

      upstream_paths = sources_doc.scan(%r{`(activerecord/(?:lib|test)/[^`]+\.rb)`}).flatten.uniq
      expect(upstream_paths).not_to be_empty
      upstream_paths.each do |upstream_path|
        expect(upstream_path).to match(
          %r{\Aactiverecord/(?:lib/(?:arel(?:/[a-z0-9_/]+)?|active_record/[a-z0-9_/]+)|test/cases/(?:arel|relation)/[a-z0-9_/]+)\.rb\z}
        )
      end

      upstream_dir = ENV["VALUE_RECORD_UPSTREAM_RAILS_DIR"]
      if upstream_dir && Dir.exist?(upstream_dir)
        upstream_paths.each do |upstream_path|
          expect(File.exist?(File.join(upstream_dir, upstream_path))).to be(true), "Missing upstream path: #{upstream_path}"
        end
      end
    end

    it "documents the manual selective update workflow, rubric, verification gates, and rehearsal trace in doc/upstream_update_playbook.md" do
      playbook_path = File.join(repo_root, "doc/upstream_update_playbook.md")
      expect(File.exist?(playbook_path)).to be(true)

      content = File.read(playbook_path)
      expect(content).to include("3f290b759c8e2ffe7c257951b1255740751355e4")
      expect(content).to include("v8.1.4.1")
      expect(content).to match(/git\b.*\bdiff --stat/)
      expect(content).to match(/git\b.*\blog\b/)
      expect(content).to include("no automatic Rails synchronization")

      %w[arel-ast dml-write-nodes pg-visitor-binds bound-sql where-clause predicate-builder].each do |area|
        expect(content).to include("`#{area}`")
      end
      expect(content).to include("out-of-scope / rejected")

      expect(content).to include("bundle exec rake")
      expect(content).to include("bundle exec rspec reference/spec")
      expect(content).to include("gem build value_record.gemspec")

      expect(content).to include("## Completed rehearsal trace")
      expect(content).to include("activerecord/test/cases/relation/where_clause_test.rb")
      expect(content).to include("activerecord/test/cases/arel/visitors/postgres_test.rb")
      expect(content).to include("activerecord/test/cases/relation/predicate_builder_test.rb")
      expect(content).to include("spec/upstream_update_rehearsal_spec.rb")
    end

    it "keeps THIRD_PARTY_NOTICES.md intact, runtime dependencies strictly bigdecimal and pg, and excludes docs from the gem" do
      notices = File.read(File.join(repo_root, "THIRD_PARTY_NOTICES.md"))
      expect(notices).to include("3f290b759c8e2ffe7c257951b1255740751355e4")
      expect(notices).to include("Copyright (c) David Heinemeier Hansson")
      expect(notices).to include("Arel originally copyright (c) 2007-2016 Nick Kallen, Bryan Helmkamp, Emilio Tagua, Aaron Patterson")

      gemspec = Gem::Specification.load(File.join(repo_root, "value_record.gemspec"))
      expect(gemspec.runtime_dependencies.map(&:name).sort).to eq(%w[bigdecimal pg])

      lockfile = Bundler::LockfileParser.new(File.read(File.join(repo_root, "Gemfile.lock")))
      expect(lockfile.specs.map(&:name) & %w[rails activerecord activemodel activesupport sequel]).to be_empty

      Tempfile.create(["value_record-rehearsal-", ".gem"], repo_root) do |file|
        Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
          Gem::Package.build(gemspec, false, false, file.path)
        end

        package = Gem::Package.new(file.path)
        expect(package.spec.runtime_dependencies.map(&:name).sort).to eq(%w[bigdecimal pg])
        expect(package.contents).to include("THIRD_PARTY_NOTICES.md", "LICENSE.txt")
        expect(package.contents).not_to include("doc/upstream_sources.md", "doc/upstream_update_playbook.md")
      end
    end
  end
end
