# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "value_record/querying"
require "value_record/record"
require "value_record/relation"

RSpec.describe ValueRecord::Relation do
  describe "immutability and initial QueryState" do
    it "initializes a deeply frozen Relation with empty QueryState and #all returning self without running SQL" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      calls = 0
      executor = ->(_rel) {
        calls += 1
        []
      }

      relation = described_class.new(user_class, executor: executor)

      expect(relation).to be_frozen
      expect(relation.model).to equal(user_class)
      expect(relation.table).to eq(ValueRecord::Arel::Table.new("users")).and be_frozen
      expect(relation.state).to be_a(ValueRecord::Relation::QueryState).and be_frozen
      expect(relation.where_clause).to eq(ValueRecord::Relation::WhereClause.empty).and be_frozen
      expect(relation.order_values).to eq([]).and be_frozen
      expect(relation.limit_value).to be_nil
      expect(relation.all).to equal(relation)
      expect(calls).to eq(0)
    end
  end

  describe "#where" do
    it "builds immutable where clauses from hash/kwargs and Arel nodes without mutating earlier relations or executing SQL" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      calls = 0
      executor = ->(_rel) {
        calls += 1
        []
      }

      base = described_class.new(user_class, executor: executor)
      mutable_name = +"Sam"

      by_kwargs = base.where(first_name: mutable_name, active: true)
      mutable_name << "uel"

      by_hash = by_kwargs.where("email" => nil)
      by_arel = by_hash.where(base.table[:id].gt(10))

      expect(base.where_clause).to eq(ValueRecord::Relation::WhereClause.empty)
      expect(by_kwargs).to be_frozen
      expect(by_kwargs.where_clause).to be_frozen
      expect(by_kwargs.where_clause.predicates.size).to eq(2)
      expect(by_kwargs.where_clause.predicates).to all(be_frozen)

      compiled_kwargs = ValueRecord::Arel::Compiler.compile(by_kwargs.where_clause.ast)
      expect(compiled_kwargs.sql).to eq(%("users"."first_name" = $1 AND "users"."active" = $2))
      expect(compiled_kwargs.binds).to eq(["Sam", true])

      compiled_hash = ValueRecord::Arel::Compiler.compile(by_hash.where_clause.ast)
      expect(compiled_hash.sql).to eq(%("users"."first_name" = $1 AND "users"."active" = $2 AND "users"."email" IS NULL))
      expect(compiled_hash.binds).to eq(["Sam", true])

      compiled_arel = ValueRecord::Arel::Compiler.compile(by_arel.where_clause.ast)
      expect(compiled_arel.sql).to eq(
        %("users"."first_name" = $1 AND "users"."active" = $2 AND "users"."email" IS NULL AND "users"."id" > 10)
      )
      expect(compiled_arel.binds).to eq(["Sam", true])

      expect(by_kwargs.where({})).to equal(by_kwargs)
      expect(calls).to eq(0)

      expect { base.where(nil) }.to raise_error(ArgumentError)
      expect { base.where("active = true") }.to raise_error(ArgumentError)
      expect { base.where(ValueRecord::Arel.sql("active = true")) }.to raise_error(ArgumentError)
      expect { base.where(42) }.to raise_error(ArgumentError)
    end

    it "uses an injected predicate_builder and preserves it across chained calls" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      built_hashes = []
      custom_builder = ->(table, conditions) {
        built_hashes << conditions
        conditions.map { |col, val| table[col.to_s].eq(val) }
      }

      base = described_class.new(user_class, predicate_builder: custom_builder)
      chained = base.where(active: true).where(id: 42)

      expect(built_hashes).to eq([{active: true}, {id: 42}])
      compiled = ValueRecord::Arel::Compiler.compile(chained.where_clause.ast)
      expect(compiled.sql).to eq(%("users"."active" = TRUE AND "users"."id" = 42))
      expect(compiled.binds).to eq([])
    end
  end

  describe "#where.not" do
    it "returns a frozen WhereChain proxy and negates single and multi-key conditions cleanly" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      base = described_class.new(user_class)
      chain = base.where

      expect(chain).to be_a(ValueRecord::Relation::WhereChain).and be_frozen

      not_nil = chain.not(email: nil)
      expect(not_nil).to be_frozen
      expect(not_nil.where_clause.predicates).to all(be_frozen)
      compiled_nil = ValueRecord::Arel::Compiler.compile(not_nil.where_clause.ast)
      expect(compiled_nil.sql).to eq(%("users"."email" IS NOT NULL))
      expect(compiled_nil.binds).to eq([])

      grouped_nor = base.where.not(first_name: "Alex", active: true)
      expect(grouped_nor).to be_frozen
      expect(grouped_nor.where_clause.predicates.size).to eq(1)
      expect(grouped_nor.where_clause.predicates).to all(be_frozen)
      expect(grouped_nor.where_clause.ast.expr).to be_frozen
      expect(grouped_nor.where_clause.ast.expr.children).to be_frozen
      compiled_nor = ValueRecord::Arel::Compiler.compile(grouped_nor.where_clause.ast)
      expect(compiled_nor.sql).to eq(%(NOT ("users"."first_name" = $1 AND "users"."active" = $2)))
      expect(compiled_nor.binds).to eq(["Alex", true])

      not_arel = base.where.not(base.table[:id].gt(10))
      compiled_arel = ValueRecord::Arel::Compiler.compile(not_arel.where_clause.ast)
      expect(compiled_arel.sql).to eq(%("users"."id" <= 10))
      expect(compiled_arel.binds).to eq([])

      expect(base.where_clause).to eq(ValueRecord::Relation::WhereClause.empty)
      expect(base.where.not({})).to equal(base)

      expect { base.where.not }.to raise_error(ArgumentError)
      expect { base.where.not(nil) }.to raise_error(ArgumentError)
      expect { base.where.not("email IS NULL") }.to raise_error(ArgumentError)
      expect { chain.where(active: true) }.to raise_error(NoMethodError)
      expect { chain.destroy_all }.to raise_error(NoMethodError)
    end
  end

  describe "#order" do
    it "appends frozen Arel order nodes, validates directions, and preserves order chains" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      base = described_class.new(user_class)
      by_symbol = base.order(:id)
      by_kwargs = by_symbol.order(created_at: "DESC", first_name: :ASC)
      by_hash_and_node = by_kwargs.order({"last_name" => "desc"}, base.table[:email].asc.nulls_last)

      expect(base.order_values).to eq([])
      expect(by_symbol).to be_frozen
      expect(by_symbol.order_values).to eq([base.table[:id].asc]).and be_frozen
      expect(by_symbol.order_values).to all(be_frozen)

      expect(by_kwargs.order_values).to eq([
        base.table[:id].asc,
        base.table[:created_at].desc,
        base.table[:first_name].asc
      ]).and be_frozen
      expect(by_kwargs.order_values).to all(be_frozen)

      expect(by_hash_and_node.order_values).to eq([
        base.table[:id].asc,
        base.table[:created_at].desc,
        base.table[:first_name].asc,
        base.table[:last_name].desc,
        base.table[:email].asc.nulls_last
      ]).and be_frozen
      expect(by_hash_and_node.order_values).to all(be_frozen)

      expect(base.order).to equal(base)
      expect(base.order({})).to equal(base)

      expect { base.order(id: :sideways) }.to raise_error(ArgumentError, /direction/i)
      expect { base.order(id: "ascending") }.to raise_error(ArgumentError, /direction/i)
      expect { base.order(id: nil) }.to raise_error(ArgumentError, /direction/i)
      expect { base.order("id DESC") }.to raise_error(ArgumentError)
      expect { base.order(123) }.to raise_error(ArgumentError)
    end
  end

  describe "#limit" do
    it "sets and clears limit_value immutably and rejects negative or non-Integer limits" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      base = described_class.new(user_class)
      limited = base.limit(5)
      zero = limited.limit(0)
      cleared = zero.limit(nil)

      expect(base.limit_value).to be_nil
      expect(limited).to be_frozen
      expect(limited.limit_value).to eq(5)
      expect(zero.limit_value).to eq(0)
      expect(cleared).to be_frozen
      expect(cleared.limit_value).to be_nil

      expect { base.limit(-1) }.to raise_error(ArgumentError)
      expect { base.limit("5") }.to raise_error(ArgumentError)
      expect { base.limit(1.5) }.to raise_error(ArgumentError)
      expect { base.limit(true) }.to raise_error(ArgumentError)
    end
  end

  describe "branching chains from a shared base relation" do
    it "keeps base, r1, and r2 deeply frozen, distinct, unmutated, and executes zero queries" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      calls = 0
      executor = ->(_rel) {
        calls += 1
        []
      }

      base = described_class.new(user_class, executor: executor).where(active: true)
      r1 = base.where(first_name: "Sam").order(id: :asc).limit(1)
      r2 = base.where.not(email: nil).order(id: :desc).limit(5)

      expect(base).to be_frozen
      expect(r1).to be_frozen
      expect(r2).to be_frozen
      expect(r1).not_to equal(base)
      expect(r2).not_to equal(base)
      expect(r1).not_to equal(r2)

      expect(ValueRecord::Arel::Compiler.compile(base.where_clause.ast).sql)
        .to eq(%("users"."active" = $1))
      expect(base.order_values).to eq([])
      expect(base.limit_value).to be_nil

      compiled_r1 = ValueRecord::Arel::Compiler.compile(r1.where_clause.ast)
      expect(compiled_r1.sql).to eq(%("users"."active" = $1 AND "users"."first_name" = $2))
      expect(compiled_r1.binds).to eq([true, "Sam"])
      expect(r1.order_values).to eq([base.table[:id].asc])
      expect(r1.limit_value).to eq(1)

      compiled_r2 = ValueRecord::Arel::Compiler.compile(r2.where_clause.ast)
      expect(compiled_r2.sql).to eq(%("users"."active" = $1 AND "users"."email" IS NOT NULL))
      expect(compiled_r2.binds).to eq([true])
      expect(r2.order_values).to eq([base.table[:id].desc])
      expect(r2.limit_value).to eq(5)

      expect(calls).to eq(0)
    end
  end

  describe "explicit load and repeat-enumeration policy (#to_a and #each)" do
    it "invokes the executor lazily on #to_a and #each without caching mutable results on the relation" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end

        fields :id, :first_name
      end

      sam = user_class.new(id: 42, first_name: "Sam")
      morgan = user_class.new(id: 57, first_name: "Morgan")

      executed_relations = []
      snapshots = [[sam], [sam, morgan], [morgan], [sam]]
      executor = ->(rel) {
        executed_relations << rel
        snapshots.shift
      }

      relation = described_class.new(user_class, executor: executor).where(active: true).limit(2)
      enum = relation.each

      expect(enum).to be_a(Enumerator)
      expect(executed_relations).to be_empty

      first_load = relation.to_a
      expect(first_load).to eq([sam]).and be_frozen
      expect(relation).to be_frozen
      expect(executed_relations).to eq([relation])

      second_load = relation.to_a
      expect(second_load).to eq([sam, morgan]).and be_frozen
      expect(executed_relations.size).to eq(2)

      yielded = []
      returned = relation.each { |record| yielded << record }
      expect(returned).to equal(relation)
      expect(yielded).to eq([morgan])
      expect(executed_relations.size).to eq(3)

      expect(enum.to_a).to eq([sam])
      expect(executed_relations.size).to eq(4)
    end

    it "raises ConfigurationError when #to_a or #each executes without a configured executor" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      relation = described_class.new(user_class).where(active: true)
      enum = relation.each

      expect(enum).to be_a(Enumerator)
      expect { relation.to_a }.to raise_error(ValueRecord::ConfigurationError, /executor/i)
      expect { relation.each { |_row| nil } }.to raise_error(ValueRecord::ConfigurationError, /executor/i)
      expect { enum.to_a }.to raise_error(ValueRecord::ConfigurationError, /executor/i)
    end
  end

  describe "value equality, inspection, and strict method surface" do
    it "compares relations by model, table, and QueryState value and formats non-executing #inspect" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      other_class = Class.new(ValueRecord::Record) do
        def self.name
          "AdminUser"
        end

        def self.table_name
          "users"
        end
      end

      calls = 0
      executor = ->(_rel) {
        calls += 1
        []
      }

      first = described_class.new(user_class, executor: executor)
        .where(active: true)
        .order(id: :asc)
        .limit(10)
      duplicate = described_class.new(user_class)
        .where(active: true)
        .order(id: :asc)
        .limit(10)
      different_limit = first.limit(5)
      different_model = described_class.new(other_class)
        .where(active: true)
        .order(id: :asc)
        .limit(10)

      expect(first).to eq(duplicate)
      expect(first).to eql(duplicate)
      expect(first.hash).to eq(duplicate.hash)
      expect(first).not_to eq(different_limit)
      expect(first).not_to eq(different_model)

      summary = first.inspect
      expect(summary).to include("ValueRecord::Relation")
      expect(summary).to include("User")
      expect(summary).to include("where=1")
      expect(summary).to include("order=1")
      expect(summary).to include("limit=10")
      expect(calls).to eq(0)
    end

    it "rejects unsupported methods without broad method_missing forwarding or blind Enumerable inclusion" do
      user_class = Class.new(ValueRecord::Record) do
        def self.name
          "User"
        end

        def self.table_name
          "users"
        end
      end

      relation = described_class.new(user_class)

      unsupported = %i[
        push
        map!
        map
        save
        destroy_all
        default_scope
        before_save
        nonexistent_method
      ]

      unsupported.each do |method_name|
        expect(relation.respond_to?(method_name)).to be(false), "expected Relation not to respond to #{method_name}"
        expect { relation.public_send(method_name) }.to raise_error(NoMethodError)
      end

      expect(described_class.ancestors).not_to include(Enumerable)
    end

    it "deep-freezes externally frozen Arel nodes that wrap mutable children" do
      user_class = Class.new(ValueRecord::Record) do
        def self.table_name
          "users"
        end
      end

      table = ValueRecord::Arel::Table.new(:users)
      mutable_value = +"secret"
      frozen_node = table[:email].eq(ValueRecord::Arel::Nodes::BindParam.new(mutable_value)).freeze

      relation = described_class.new(user_class).where(frozen_node)
      mutable_value.replace("mutated")

      predicates = relation.where_clause.predicates
      expect(predicates.first).to be_frozen
      expect(predicates.first.right).to be_frozen
      expect(predicates.first.right.value).to eq("secret").and be_frozen
    end

    it "deep-freezes Casted values, Matches escape strings, and SelectStatement subqueries" do
      user_class = Class.new(ValueRecord::Record) do
        def self.table_name
          "users"
        end
      end

      table = ValueRecord::Arel::Table.new(:users)

      mutable_email = +"alice@example.com"
      casted_relation = described_class.new(user_class).where(table[:email].eq(mutable_email))
      mutable_email.replace("mallory@example.com")
      expect(casted_relation.compiled_query.sql).to eq('SELECT "users".* FROM "users" WHERE "users"."email" = $1')
      expect(casted_relation.compiled_query.binds).to eq(["alice@example.com"])

      mutable_escape = +"\\"
      mutable_pattern = +"a%"
      matches_relation = described_class.new(user_class).where(table[:email].matches(mutable_pattern, mutable_escape, true))
      mutable_escape.replace("!")
      mutable_pattern.replace("z%")
      expect(matches_relation.compiled_query.sql).to eq('SELECT "users".* FROM "users" WHERE "users"."email" LIKE $1 ESCAPE $2')
      expect(matches_relation.compiled_query.binds).to eq(["a%", "\\"])
      expect(matches_relation.where_clause.predicates.first.escape).to be_frozen
      expect(matches_relation.where_clause.predicates.first.escape.value).to be_frozen

      subquery_table = ValueRecord::Arel::Table.new(+"posts")
      subquery_manager = subquery_table.from.project(subquery_table[:user_id]).where(subquery_table[:status].eq(+"published"))
      frozen_subquery = subquery_manager.ast.freeze
      subquery_relation = described_class.new(user_class).where(table[:id].in(frozen_subquery))
      subquery_manager.where(subquery_table[:id].gt(999))
      subquery_table.name.replace("hacked")

      expect(subquery_relation.compiled_query.sql).to eq(
        'SELECT "users".* FROM "users" WHERE "users"."id" IN (SELECT "posts"."user_id" FROM "posts" WHERE "posts"."status" = $1)'
      )
      expect(subquery_relation.compiled_query.binds).to eq(["published"])
      frozen_in_subquery = subquery_relation.where_clause.predicates.first.right
      expect(frozen_in_subquery).to be_frozen
      expect(frozen_in_subquery.cores).to be_frozen
      expect(frozen_in_subquery.cores.first.wheres).to be_frozen
    end
  end

  describe ValueRecord::Querying do
    it "exposes explicit class query entry points, default and custom table_name, and optional query_executor" do
      user_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        def self.name
          "Admin::User"
        end

        fields :id, :email
      end

      blog_post_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        def self.name
          "BlogPost"
        end
      end

      company_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        def self.name
          "Company"
        end
      end

      custom_setter_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        self.table_name = "legacy_users"
      end

      custom_dsl_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        table_name "custom_accounts"
      end

      anonymous_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying
      end

      expect(user_class.table_name).to eq("users").and be_frozen
      expect(blog_post_class.table_name).to eq("blog_posts").and be_frozen
      expect(company_class.table_name).to eq("companies").and be_frozen
      expect(custom_setter_class.table_name).to eq("legacy_users").and be_frozen
      expect(custom_dsl_class.table_name).to eq("custom_accounts").and be_frozen
      expect { anonymous_class.table_name }.to raise_error(ValueRecord::ConfigurationError)

      expect(user_class.arel_table).to eq(ValueRecord::Arel::Table.new("users")).and be_frozen
      expect(user_class.query_executor).to be_nil

      all_rel = user_class.all
      where_rel = user_class.where(active: true)
      where_not_rel = user_class.where.not(email: nil)
      order_rel = user_class.order(id: :desc)
      limit_rel = user_class.limit(3)

      expect(all_rel).to be_a(ValueRecord::Relation).and be_frozen
      expect(all_rel.model).to equal(user_class)
      expect(all_rel.table).to eq(ValueRecord::Arel::Table.new("users"))
      expect(where_rel).to eq(all_rel.where(active: true))
      expect(where_not_rel).to eq(all_rel.where.not(email: nil))
      expect(order_rel).to eq(all_rel.order(id: :desc))
      expect(limit_rel).to eq(all_rel.limit(3))
      expect { where_rel.to_a }.to raise_error(ValueRecord::ConfigurationError)

      row = user_class.new(id: 42, email: "sam@example.com")
      executed = []
      user_class.query_executor = ->(rel) {
        executed << rel
        [row]
      }

      expect(user_class.where(id: 42).limit(1).to_a).to eq([row]).and be_frozen
      expect(executed.size).to eq(1)
      expect(executed.first).to eq(user_class.where(id: 42).limit(1))
    end

    it "omits default_scope and lifecycle callbacks on classes and keeps all query methods off record instances" do
      user_class = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying

        def self.name
          "User"
        end

        fields :id, :first_name
      end

      forbidden_class_methods = %i[
        default_scope
        before_save
        after_save
        before_create
        after_create
        before_update
        after_update
        before_destroy
        after_destroy
      ]

      forbidden_class_methods.each do |method_name|
        expect(user_class.respond_to?(method_name)).to be(false), "expected #{method_name} not to exist on model class"
      end

      user = user_class.new(id: 42, first_name: "Sam")
      forbidden_instance_methods = %i[
        all
        where
        order
        limit
        table_name
        arel_table
        query_executor
        save
        reload
        destroy
      ]

      forbidden_instance_methods.each do |method_name|
        expect(user.respond_to?(method_name)).to be(false), "expected #{method_name} not to exist on record instance"
      end
    end
  end

  describe "isolation" do
    it "loads relation and querying without pg, Rails, Sequel, or Ruby core monkey-patches", :isolation do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record/querying"
        require "value_record/record"
        require "value_record/relation"

        user_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          table_name "users"
        end
        relation = user_class.where(active: true).where.not(email: nil).order(id: :asc).limit(5)
        abort "Relation was not frozen" unless relation.frozen?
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
  end
end
