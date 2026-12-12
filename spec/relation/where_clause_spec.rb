# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/relation/where_clause"

RSpec.describe ValueRecord::Relation::WhereClause do
  def compile_sql(clause_or_node)
    node = clause_or_node.is_a?(described_class) ? clause_or_node.ast : clause_or_node
    return nil if node.nil?

    ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new).compile(node)
  end

  describe "empty clause, immutability, and equality" do
    it "provides a frozen empty clause with empty? and any? predicates" do
      empty = described_class.empty

      expect(empty).to be_frozen
      expect(empty.predicates).to eq([]).and be_frozen
      expect(empty.to_a).to eq([]).and be_frozen
      expect(empty).to be_empty
      expect(empty.any?).to be(false)
      expect(described_class.empty).to equal(empty)
      expect(described_class.new).to eq(empty)
    end

    it "freezes the clause and defensively duplicates the input predicates array" do
      users = ValueRecord::Arel::Table.new(:users)
      input = [users[:id].eq(42)]
      clause = described_class.new(input)

      input << users[:active].eq(true)

      expect(clause).to be_frozen
      expect(clause.predicates).to be_frozen
      expect(clause.predicates).to eq([users[:id].eq(42)])
      expect(clause.to_a).to equal(clause.predicates)
      expect(clause).not_to be_empty
      expect(clause.any?).to be(true)
      expect { clause.predicates << users[:email].eq("a@b.com") }.to raise_error(FrozenError)
    end

    it "compares clauses by value with ==, eql?, and hash" do
      users = ValueRecord::Arel::Table.new(:users)
      first = described_class.new([users[:id].eq(42), users[:active].eq(true)])
      duplicate = described_class.new([users[:id].eq(42), users[:active].eq(true)])
      different_order = described_class.new([users[:active].eq(true), users[:id].eq(42)])
      different_value = described_class.new([users[:id].eq(43), users[:active].eq(true)])

      expect(first).to eq(duplicate)
      expect(first).to eql(duplicate)
      expect(first.hash).to eq(duplicate.hash)
      expect(first).not_to eq(different_order)
      expect(first).not_to eq(different_value)
      expect(first).not_to eq([users[:id].eq(42), users[:active].eq(true)])
    end
  end

  describe "conjunction (+), difference (-), union (|), and ast" do
    it "combines clauses with +, -, and | without mutating either operand" do
      users = ValueRecord::Arel::Table.new(:users)
      first_name = users[:first_name].eq("Alex")
      active = users[:active].eq(true)
      company = users[:company_id].eq(1)

      left = described_class.new([first_name, active])
      right = described_class.new([active, company])

      added = left + right
      subtracted = left - right
      unioned = left | right

      expect(added).to be_frozen
      expect(added.predicates).to eq([first_name, active, active, company]).and be_frozen
      expect(subtracted).to be_frozen
      expect(subtracted.predicates).to eq([first_name]).and be_frozen
      expect(unioned).to be_frozen
      expect(unioned.predicates).to eq([first_name, active, company]).and be_frozen

      expect(left.predicates).to eq([first_name, active])
      expect(right.predicates).to eq([active, company])
    end

    it "builds nil for empty, the single node for one predicate, and And for multiple predicates" do
      users = ValueRecord::Arel::Table.new(:users)
      first_name = users[:first_name].eq("Alex")
      active = users[:active].eq(true)

      expect(described_class.empty.ast).to be_nil
      expect(described_class.new([""]).ast).to be_nil

      single = described_class.new([first_name])
      expect(single.ast).to eq(first_name)
      expect(compile_sql(single)).to eq(%("users"."first_name" = 'Alex'))

      combined = described_class.new([first_name, active])
      expect(combined.ast).to be_a(ValueRecord::Arel::Nodes::And)
      expect(compile_sql(combined)).to eq(%("users"."first_name" = 'Alex' AND "users"."active" = TRUE))
    end

    it "wraps SqlLiteral predicates in Grouping when combined with other predicates so OR precedence does not leak" do
      users = ValueRecord::Arel::Table.new(:users)
      raw_or = ValueRecord::Arel.sql("first_name = 'Alex' OR first_name = 'Sam'")
      active = users[:active].eq(true)

      solo = described_class.new([raw_or])
      expect(solo.ast).to eq(raw_or)
      expect(compile_sql(solo)).to eq("first_name = 'Alex' OR first_name = 'Sam'")

      combined = solo + described_class.new([active])
      expect(combined.ast).to be_a(ValueRecord::Arel::Nodes::And)
      expect(combined.ast.children.first).to eq(ValueRecord::Arel::Nodes::Grouping.new(raw_or))
      expect(compile_sql(combined)).to eq(
        %((first_name = 'Alex' OR first_name = 'Sam') AND "users"."active" = TRUE)
      )
    end
  end

  describe "disjunction (or)" do
    it "extracts shared predicates outside the OR grouping without mutating operands" do
      users = ValueRecord::Arel::Table.new(:users)
      active = users[:active].eq(true)
      alex = users[:first_name].eq("Alex")
      sam = users[:first_name].eq("Sam")

      left = described_class.new([active, alex])
      right = described_class.new([active, sam])

      combined = left.or(right)

      expect(combined).to be_frozen
      expect(combined.predicates).to be_frozen
      expect(compile_sql(combined)).to eq(
        %("users"."active" = TRUE AND ("users"."first_name" = 'Alex' OR "users"."first_name" = 'Sam'))
      )
      expect(left.predicates).to eq([active, alex])
      expect(right.predicates).to eq([active, sam])
    end

    it "flattens chained OR terms and preserves shared predicates across chains" do
      users = ValueRecord::Arel::Table.new(:users)
      active = users[:active].eq(true)
      alex = users[:first_name].eq("Alex")
      sam = users[:first_name].eq("Sam")
      ari = users[:first_name].eq("Ari")

      chained = described_class.new([alex]).or(described_class.new([sam])).or(described_class.new([ari]))
      expect(compile_sql(chained)).to eq(
        %(("users"."first_name" = 'Alex' OR "users"."first_name" = 'Sam' OR "users"."first_name" = 'Ari'))
      )

      shared_chain = described_class.new([active, alex])
        .or(described_class.new([active, sam]))
        .or(described_class.new([active, ari]))
      expect(compile_sql(shared_chain)).to eq(
        %("users"."active" = TRUE AND ("users"."first_name" = 'Alex' OR "users"."first_name" = 'Sam' OR "users"."first_name" = 'Ari'))
      )
    end

    it "simplifies empty clauses and subsumed conjunctions matching Active Record SQL semantics" do
      users = ValueRecord::Arel::Table.new(:users)
      active = users[:active].eq(true)
      alex = users[:first_name].eq("Alex")

      only_active = described_class.new([active])
      active_alex = described_class.new([active, alex])

      expect(described_class.empty.or(only_active)).to eq(described_class.empty).and be_frozen
      expect(only_active.or(described_class.empty)).to eq(described_class.empty).and be_frozen
      expect(only_active.or(active_alex)).to eq(only_active).and be_frozen
      expect(active_alex.or(only_active)).to eq(only_active).and be_frozen
    end
  end

  describe "inversion (invert)" do
    it "returns WhereClause.empty when inverting an empty clause" do
      expect(described_class.empty.invert).to eq(described_class.empty).and be_frozen
      expect(described_class.new([""]).invert).to eq(described_class.empty).and be_frozen
    end

    it "directly inverts single predicates matching Active Record 8.1 semantics" do
      users = ValueRecord::Arel::Table.new(:users)

      expect(compile_sql(described_class.new([users[:id].eq(42)]).invert))
        .to eq(%("users"."id" != 42))
      expect(compile_sql(described_class.new([users[:id].not_eq(42)]).invert))
        .to eq(%("users"."id" = 42))
      expect(compile_sql(described_class.new([users[:email].eq(nil)]).invert))
        .to eq(%("users"."email" IS NOT NULL))
      expect(compile_sql(described_class.new([users[:email].not_eq(nil)]).invert))
        .to eq(%("users"."email" IS NULL))
      expect(compile_sql(described_class.new([users[:id].in([42, 43])]).invert))
        .to eq(%("users"."id" NOT IN (42, 43)))
      expect(compile_sql(described_class.new([users[:id].not_in([42, 43])]).invert))
        .to eq(%("users"."id" IN (42, 43)))
      expect(compile_sql(described_class.new([users[:lock_version].gt(1)]).invert))
        .to eq(%("users"."lock_version" <= 1))
      expect(compile_sql(described_class.new([users[:lock_version].gteq(1)]).invert))
        .to eq(%("users"."lock_version" < 1))
      expect(compile_sql(described_class.new([users[:lock_version].lt(1)]).invert))
        .to eq(%("users"."lock_version" >= 1))
      expect(compile_sql(described_class.new([users[:lock_version].lteq(1)]).invert))
        .to eq(%("users"."lock_version" > 1))
      expect(compile_sql(described_class.new([users[:lock_version].between(1..5)]).invert))
        .to eq(%(NOT ("users"."lock_version" BETWEEN 1 AND 5)))
      expect(described_class.new([users[:email].is_distinct_from(nil)]).invert.ast)
        .to eq(users[:email].is_not_distinct_from(nil))
      expect(described_class.new([users[:email].is_not_distinct_from(nil)]).invert.ast)
        .to eq(users[:email].is_distinct_from(nil))
      expect(compile_sql(described_class.new([ValueRecord::Arel::Nodes::True.new]).invert))
        .to eq("NOT (TRUE)")
      expect(compile_sql(described_class.new([ValueRecord::Arel::Nodes::False.new]).invert))
        .to eq("NOT (FALSE)")
    end

    it "inverts SqlLiteral, Not, And, Or, and raises ArgumentError on nil" do
      users = ValueRecord::Arel::Table.new(:users)
      raw_sql = ValueRecord::Arel.sql("first_name = 'Alex' OR active = FALSE")
      inverted_sql = described_class.new([raw_sql]).invert

      expect(inverted_sql.ast).to eq(
        ValueRecord::Arel::Nodes::Not.new(ValueRecord::Arel::Nodes::Grouping.new(raw_sql))
      )
      expect(compile_sql(inverted_sql)).to eq("NOT ((first_name = 'Alex' OR active = FALSE))")

      double_inverted_sql = inverted_sql.invert
      expect(compile_sql(double_inverted_sql)).to eq("(first_name = 'Alex' OR active = FALSE)")

      and_node = users[:first_name].eq("Alex").and(users[:active].eq(true))
      expect(compile_sql(described_class.new([and_node]).invert))
        .to eq(%(NOT ("users"."first_name" = 'Alex' AND "users"."active" = TRUE)))

      or_node = ValueRecord::Arel::Nodes::Or.new([users[:first_name].eq("Alex"), users[:first_name].eq("Sam")])
      inverted_or = described_class.new([or_node]).invert
      expect(compile_sql(inverted_or))
        .to eq(%(NOT ("users"."first_name" = 'Alex' OR "users"."first_name" = 'Sam')))
      expect(compile_sql(inverted_or.invert))
        .to eq(%(("users"."first_name" = 'Alex' OR "users"."first_name" = 'Sam')))

      expect { described_class.new([nil]).invert }.to raise_error(ArgumentError, /nil/)
    end

    it "negates multi-predicate clauses as a single grouped NOR rather than per-predicate negation" do
      users = ValueRecord::Arel::Table.new(:users)
      clause = described_class.new([users[:first_name].eq("Alex"), users[:active].eq(true)])
      inverted = clause.invert

      expect(inverted).to be_frozen
      expect(inverted.predicates).to be_frozen
      expect(inverted.predicates.size).to eq(1)
      expect(inverted.ast).to be_a(ValueRecord::Arel::Nodes::Not)
      expect(compile_sql(inverted))
        .to eq(%(NOT ("users"."first_name" = 'Alex' AND "users"."active" = TRUE)))
      expect(clause.predicates).to eq([users[:first_name].eq("Alex"), users[:active].eq(true)])
    end

    it "matches Active Record 8.1 grouped NOR semantics on real PostgreSQL fixture rows" do
      TestSupport::TestDatabase.setup!
      adapter = ValueRecord::Adapter.from_config(
        {dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test"), pool_size: 1},
        connector: ->(_) { TestSupport::TestDatabase.connect }
      )

      begin
        adapter.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }

        users = ValueRecord::Arel::Table.new(:users)
        visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)

        query_ids = lambda do |where_clause|
          select = users.project(users[:id]).where(where_clause.ast).order(users[:id].asc)
          adapter.execute(visitor.compile(select.ast)).rows.map(&:first)
        end

        # Active Alex (row 43) vs inactive Alex (row 44): grouped NOR keeps row 44, while
        # per-predicate negation drops row 44 (and every other active user).
        grouped_nor = described_class.new([users[:first_name].eq("Alex"), users[:active].eq(true)]).invert
        per_predicate_negation = described_class.new([users[:first_name].not_eq("Alex"), users[:active].not_eq(true)])

        expect(query_ids.call(grouped_nor)).to eq([42, 44, 45, 46])
        expect(query_ids.call(per_predicate_negation)).to eq([])

        # NULL email row 45 (Ari Patel, email: nil, active: true):
        # NOT (NULL AND FALSE) => NOT (FALSE) => TRUE (row 45 included),
        # whereas (email != 'alex@example.com' AND active != FALSE) => NULL AND TRUE => NULL (row 45 excluded).
        null_aware_nor = described_class.new([users[:email].eq("alex@example.com"), users[:active].eq(false)]).invert
        null_blind_negation = described_class.new([users[:email].not_eq("alex@example.com"), users[:active].not_eq(false)])

        expect(query_ids.call(null_aware_nor)).to eq([42, 43, 44, 45, 46])
        expect(query_ids.call(null_blind_negation)).to eq([42, 46])

        # Single NULL equality/inequality inversion against real rows.
        expect(query_ids.call(described_class.new([users[:email].eq(nil)]).invert)).to eq([42, 43, 44, 46])
        expect(query_ids.call(described_class.new([users[:email].not_eq(nil)]).invert)).to eq([45])
      ensure
        adapter.close
        TestSupport::TestDatabase.reset!
      end
    end
  end

  describe "column replacement (except and merge)" do
    it "removes predicates referencing the excepted column across predicate kinds without mutating self" do
      users = ValueRecord::Arel::Table.new(:users)
      keep = users[:first_name].eq("Alex")
      email_predicates = [
        users[:email].eq("alex@example.com"),
        users[:email].not_eq("spam@example.com"),
        users[:email].in(["alex@example.com", "sam@example.com"]),
        users[:email].not_in(["banned@example.com"]),
        users[:email].between("a".."z"),
        users[:email].gt("a"),
        users[:email].lteq("z"),
        users[:email].is_distinct_from(nil),
        users[:email].matches("%@example.com"),
        users[:email].does_not_match("%spam%"),
        ValueRecord::Arel::Nodes::Not.new(users[:email].eq("blocked@example.com")),
        ValueRecord::Arel::Nodes::Grouping.new(users[:email].eq("a@example.com").or(users[:email].eq("b@example.com")))
      ]

      clause = described_class.new([keep] + email_predicates)

      by_symbol = clause.except(:email)
      by_string = clause.except("email")

      expect(by_symbol).to be_frozen
      expect(by_symbol.predicates).to eq([keep]).and be_frozen
      expect(by_string).to eq(by_symbol)
      expect(clause.predicates.size).to eq(1 + email_predicates.size)
    end

    it "keeps multi-column compound predicates unless all referenced columns are excepted" do
      users = ValueRecord::Arel::Table.new(:users)
      grouped_not = described_class.new([users[:email].eq("alex@example.com"), users[:active].eq(true)]).invert
      extra = described_class.new([users[:email].not_eq(nil)])
      clause = grouped_not + extra

      except_email = clause.except(:email)
      expect(except_email.predicates).to eq(grouped_not.predicates)

      except_both = clause.except(:email, :active)
      expect(except_both).to eq(described_class.empty)
    end

    it "supports table-qualified except via hash, dotted string, and Attribute without touching other tables" do
      users = ValueRecord::Arel::Table.new(:users)
      posts = ValueRecord::Arel::Table.new(:posts)
      authors = ValueRecord::Arel::Table.new(:users, as: :authors)

      user_id = users[:id].eq(42)
      user_active = users[:active].eq(true)
      post_id = posts[:id].eq(1)
      author_id = authors[:id].eq(43)

      clause = described_class.new([user_id, user_active, post_id])

      expect(clause.except(users: :id).predicates).to eq([user_active, post_id])
      expect(clause.except("users" => "id").predicates).to eq([user_active, post_id])
      expect(clause.except(users: [:id, :active]).predicates).to eq([post_id])
      expect(clause.except("users.id").predicates).to eq([user_active, post_id])
      expect(clause.except(users[:id]).predicates).to eq([user_active, post_id])
      expect(clause.except(:id).predicates).to eq([user_active])

      aliased_clause = described_class.new([author_id, post_id])
      expect(aliased_clause.except(authors: :id).predicates).to eq([post_id])
      expect(aliased_clause.except(authors[:id]).predicates).to eq([post_id])
    end

    it "merges clauses by replacing matching table/column predicates and preserving untouched predicates" do
      users = ValueRecord::Arel::Table.new(:users)
      posts = ValueRecord::Arel::Table.new(:posts)

      base = described_class.new([
        users[:first_name].eq("Alex"),
        users[:active].eq(true),
        posts[:id].eq(1),
        ValueRecord::Arel.sql("users.lock_version >= 0")
      ])
      override = described_class.new([
        users[:active].eq(false),
        users[:email].matches("%@example.com")
      ])

      merged = base.merge(override)

      expect(merged).to be_frozen
      expect(merged.predicates).to be_frozen
      expect(merged.predicates).to eq([
        users[:first_name].eq("Alex"),
        posts[:id].eq(1),
        ValueRecord::Arel.sql("users.lock_version >= 0"),
        users[:active].eq(false),
        users[:email].matches("%@example.com")
      ])
      expect(base.predicates.size).to eq(4)
      expect(override.predicates.size).to eq(2)
      expect(base.merge(described_class.empty)).to eq(base)
    end
  end

  describe "to_h and contradiction?" do
    it "extracts equality hashes, unwrapping Casted, Quoted, BindParam, and In arrays" do
      users = ValueRecord::Arel::Table.new(:users)
      posts = ValueRecord::Arel::Table.new(:posts)
      bind_value = Data.define(:value_before_type_cast).new("bound@example.com")

      clause = described_class.new([
        users[:first_name].eq("Alex"),
        ValueRecord::Arel::Nodes::Equality.new(users[:last_name], ValueRecord::Arel::Nodes::Quoted.new("Lee")),
        ValueRecord::Arel::Nodes::Equality.new(users[:email], ValueRecord::Arel::Nodes::BindParam.new(bind_value)),
        users[:id].in([42, 43]),
        users[:lock_version].gt(0),
        ValueRecord::Arel::Nodes::And.new([users[:active].eq(true), posts[:published].eq(true)]),
        ValueRecord::Arel.sql("LOWER(users.email)").eq("alex@example.com"),
        ValueRecord::Arel.sql("1 = 1")
      ])

      expect(clause.to_h).to eq(
        "first_name" => "Alex",
        "last_name" => "Lee",
        "email" => "bound@example.com",
        "id" => [42, 43],
        "active" => true,
        "published" => true
      )
      expect(clause.to_h("users")).to eq(
        "first_name" => "Alex",
        "last_name" => "Lee",
        "email" => "bound@example.com",
        "id" => [42, 43],
        "active" => true
      )
      expect(clause.to_h(:posts)).to eq("published" => true)
      expect(clause.to_h("users", equality_only: true)).to eq(
        "first_name" => "Alex",
        "last_name" => "Lee",
        "email" => "bound@example.com",
        "active" => true
      )
    end

    it "detects contradictions for empty IN, False nodes, and unboundable equalities" do
      users = ValueRecord::Arel::Table.new(:users)
      unboundable = Struct.new(:unboundable?).new(true)

      expect(described_class.empty.contradiction?).to be(false)
      expect(described_class.new([users[:id].eq(42)]).contradiction?).to be(false)
      expect(described_class.new([users[:id].in([42])]).contradiction?).to be(false)
      expect(described_class.new([users[:id].not_in([])]).contradiction?).to be(false)

      expect(described_class.new([users[:id].in([])]).contradiction?).to be(true)
      expect(described_class.new([users[:active].eq(true), ValueRecord::Arel::Nodes::False.new]).contradiction?).to be(true)
      expect(
        described_class.new([
          ValueRecord::Arel::Nodes::Equality.new(users[:id], ValueRecord::Arel::Nodes::BindParam.new(unboundable))
        ]).contradiction?
      ).to be(true)
    end
  end

  describe "isolation and upstream attribution" do
    it "loads cleanly without pg, Rails, Sequel, or Ruby core monkey-patches", :isolation do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record/relation/where_clause"
        after = snapshot.call

        core_classes.each do |klass|
          added_instance = after[klass][0] - before[klass][0]
          added_singleton = after[klass][1] - before[klass][1]
          unless added_instance.empty? && added_singleton.empty?
            abort "Core class #{klass} patched: instance=#{added_instance.inspect}, singleton=#{added_singleton.inspect}"
          end
        end

        abort "Defined top-level ::ActiveRecord" if defined?(::ActiveRecord)
        abort "Defined top-level ::Arel" if defined?(::Arel)
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
        expect(status).to be_success, stderr
      end
    end

    it "includes the pinned Rails v8.1.4.1 attribution header in lib/value_record/relation/where_clause.rb" do
      path = File.expand_path("../../lib/value_record/relation/where_clause.rb", __dir__)
      lines = File.readlines(path, chomp: true).first(6)

      expect(lines[0]).to eq("# frozen_string_literal: true")
      expect(lines[1]).to eq("")
      expect(lines[2]).to eq("# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)")
      expect(lines[3]).to eq("# Source: activerecord/lib/active_record/relation/where_clause.rb")
      expect(lines[4]).to eq("# License: MIT (see THIRD_PARTY_NOTICES.md)")
      expect(lines[5]).to match(/\A# Local changes: .+/)
    end
  end
end
