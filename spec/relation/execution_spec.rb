# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "ValueRecord::Relation execution" do
  def build_user_class(adapter: nil, table: "users")
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      def self.name
        "User"
      end

      def full_name
        "#{first_name} #{last_name}"
      end
    end
    klass.table_name = table unless table.nil?
    klass.adapter = adapter unless adapter.nil?
    klass
  end

  def with_seeded_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter, connection
    end
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  after(:context) { TestSupport::TestDatabase.reset! }

  describe "end-to-end PostgreSQL reads" do
    it "runs User.where(active: true).order(id: :asc).limit(2).to_a with 1 application query, frozen typed snapshots, and 0 queries on field reads" do
      with_seeded_adapter do |adapter|
        user_class = nil
        setup_queries = adapter.count_queries(include_schema: true) do
          user_class = build_user_class(adapter: adapter)
          user_class.all
        end
        expect(setup_queries).to eq(0)

        # Warm the schema cache once before measuring the warm read path.
        user_class.table_metadata

        capture = adapter.capture_queries(include_schema: true) do
          user_class.where(active: true).order(id: :asc).limit(2).to_a
        end

        users = capture.result
        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)
        expect(capture.application_events.first.category).to eq(:select)
        expect(capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC LIMIT 2'
        )
        expect(capture.application_events.first.bind_count).to eq(1)

        expect(users).to be_frozen
        expect(users.size).to eq(2)
        expect(users).to all(be_instance_of(user_class).and(be_frozen))

        sam, alex = users
        expect(sam.id).to eql(42)
        expect(sam.company_id).to eql(1)
        expect(sam.first_name).to eql("Sam")
        expect(sam.last_name).to eql("Rivera")
        expect(sam.email).to eql("sam@example.com")
        expect(sam.active).to be(true)
        expect(sam.lock_version).to eql(0)
        expect(sam.bio).to eql("Editor")
        expect(sam.created_at).to eq(Time.utc(2025, 1, 1)).and be_utc
        expect(sam.updated_at).to eq(Time.utc(2025, 1, 1, 12)).and be_utc

        expect(alex.id).to eql(43)
        expect(alex.first_name).to eql("Alex")
        expect(alex.last_name).to eql("Lee")
        expect(alex.email).to eql("alex@example.com")
        expect(alex.active).to be(true)
        expect(alex.bio).to be_nil

        users.each do |user|
          expect(user).to be_persisted
          expect(user).not_to be_new_record
          expect(user.changes).to eq({}).and be_frozen
          expect(user).not_to be_changed
        end

        expect(user_class).to be_schema_loaded
        expect(user_class.attribute_types.keys).to eq(user_class.table_metadata.column_names)

        read_queries = adapter.count_queries(include_schema: true) do
          expect(sam.full_name).to eq("Sam Rivera")
          expect(alex.full_name).to eq("Alex Lee")
          expect(sam.to_h).to eql(TestSupport::Fixtures.data.fetch(:users)[0])
          expect(alex.to_h).to eql(TestSupport::Fixtures.data.fetch(:users)[1])
          expect(sam.changes).to eq({})
          expect(sam.inspect).to include("User", "id=42", 'first_name="Sam"')
        end
        expect(read_queries).to eq(0)
      end
    end

    it "counts 1 application query and 1 cached schema query on a cold schema cache" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)

        cold_capture = adapter.capture_queries(include_schema: true) do
          user_class.where(active: true).order(id: :asc).limit(2).to_a
        end
        expect(cold_capture.schema_events.size).to eq(1)
        expect(cold_capture.application_events.size).to eq(1)
        expect(cold_capture.result.map(&:id)).to eq([42, 43])

        warm_app_capture = adapter.capture_queries do
          user_class.where(active: true).order(id: :asc).limit(2).to_a
        end
        expect(warm_app_capture.count).to eq(1)
        expect(warm_app_capture.application_events.size).to eq(1)
        expect(warm_app_capture.result.map(&:id)).to eq([42, 43])
      end
    end

    it "casts valid scalar inputs on the typed predicate path before querying PostgreSQL" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)

        users = user_class.where(id: "042").to_a
        expect(users.size).to eq(1)
        expect(users.first.id).to eql(42)
        expect(users.first.full_name).to eq("Sam Rivera")
      end
    end

    it "handles empty result sets and limit(0) cleanly while binding model schema" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)

        rows = user_class.where(active: true).limit(0).to_a
        expect(rows).to eq([]).and be_frozen
        expect(user_class).to be_schema_loaded
        expect(user_class.members).to eq(user_class.table_metadata.column_names)
      end
    end
  end

  describe "#where.not end-to-end" do
    it "negates NULL predicates and multi-column grouped NOR hashes accurately" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)

        active_with_email = user_class.where(active: true).where.not(email: nil).order(id: :asc)
        expect(active_with_email.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" IS NOT NULL ORDER BY "users"."id" ASC'
        )
        expect(active_with_email.to_a.map(&:id)).to eq([42, 43, 46])

        grouped_nor = user_class.where.not(first_name: "Alex", active: true).order(id: :asc)
        expect(grouped_nor.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE NOT ("users"."first_name" = $1 AND "users"."active" = $2) ORDER BY "users"."id" ASC'
        )
        expect(grouped_nor.to_a.map(&:id)).to eq([42, 44, 45, 46])
      end
    end
  end

  describe "#to_sql and #compiled_query inspection" do
    it "returns frozen PostgreSQL SQL with $1..$N placeholders, executes 0 queries, and never leaks bind values" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)
        user_class.table_metadata

        secret = "secret-email-token@example.com"
        sql = nil
        secret_sql = nil
        compiled = nil

        queries = adapter.count_queries(include_schema: true) do
          relation = user_class.where(active: true).order(id: :asc).limit(2)
          sql = relation.to_sql
          compiled = relation.compiled_query
          secret_sql = user_class.where(email: secret).to_sql
        end

        expect(queries).to eq(0)
        expect(sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC LIMIT 2'
        ).and be_frozen
        expect(compiled).to be_a(ValueRecord::Arel::CompiledQuery).and be_frozen
        expect(compiled.sql).to eq(sql)
        expect(compiled.binds).to eq(["t"]).and be_frozen

        expect(secret_sql).to eq('SELECT "users".* FROM "users" WHERE "users"."email" = $1').and be_frozen
        expect(secret_sql).not_to include(secret)
        expect(secret_sql).not_to include("secret-email-token")
      end
    end

    it "compiles #to_sql with zero database setup when no adapter or executor is configured" do
      user_class = build_user_class(adapter: nil)
      secret = "secret-token-xyz@example.com"

      relation = user_class.where(email: secret, active: true).order(id: :asc).limit(2)
      sql = relation.to_sql

      expect(sql).to eq(
        'SELECT "users".* FROM "users" WHERE "users"."email" = $1 AND "users"."active" = $2 ORDER BY "users"."id" ASC LIMIT 2'
      ).and be_frozen
      expect(sql).not_to include(secret)
      expect(sql).not_to include("secret-token-xyz")
    end

    it "skips server-side prepared statements for variable-size IN lists while binding Arel literals safely" do
      with_seeded_adapter do |adapter, connection|
        user_class = build_user_class(adapter: adapter)
        user_class.table_metadata

        expect(connection.exec("SELECT name FROM pg_prepared_statements").ntuples).to eq(0)

        expect(user_class.where(id: [42, 43]).order(id: :asc).to_a.map(&:id)).to eq([42, 43])
        expect(connection.exec("SELECT name FROM pg_prepared_statements").ntuples).to eq(0)

        compiled = user_class.where(user_class.arel_table[:email].eq("sam@example.com")).compiled_query
        expect(compiled.sql).to eq('SELECT "users".* FROM "users" WHERE "users"."email" = $1')
        expect(compiled.binds).to eq(["sam@example.com"])
        expect(user_class.where(user_class.arel_table[:email].eq("sam@example.com")).to_a.map(&:id)).to eq([42])
        expect(connection.exec("SELECT name FROM pg_prepared_statements").ntuples).to eq(1)
      end
    end
  end

  describe "stable query reuse, #each, and branching" do
    it "re-executes cleanly without mutating the relation, observes rows inserted between calls, and isolates branches" do
      with_seeded_adapter do |adapter, connection|
        user_class = build_user_class(adapter: adapter)
        user_class.table_metadata

        rel = user_class.where(active: true).order(id: :asc).limit(2)
        first_run = rel.to_a
        second_run = rel.to_a

        expect(first_run).to eq(second_run)
        expect(first_run).to be_frozen
        expect(second_run).to be_frozen
        expect(first_run).not_to equal(second_run)
        expect(first_run.map(&:id)).to eq([42, 43])

        branched = rel.where.not(id: 42).limit(1)
        expect(branched.to_a.map(&:id)).to eq([43])
        expect(rel.to_a.map(&:id)).to eq([42, 43])

        yielded = []
        returned = rel.each { |user| yielded << user.id }
        expect(returned).to equal(rel)
        expect(yielded).to eq([42, 43])

        lazy_enum = nil
        enum_creation_queries = adapter.count_queries(include_schema: true) do
          lazy_enum = rel.each
        end
        expect(enum_creation_queries).to eq(0)
        expect(lazy_enum).to be_a(Enumerator)
        expect(lazy_enum.map(&:id)).to eq([42, 43])

        connection.exec_params(
          "INSERT INTO users (id, first_name, last_name, email, active) VALUES ($1, $2, $3, $4, $5)",
          [1, "Morgan", "Chen", "morgan@example.com", true]
        )

        third_run = rel.to_a
        expect(third_run.map(&:id)).to eq([1, 42])
        expect(rel).to be_frozen
      end
    end
  end

  describe "typed error and schema validation" do
    it "rejects unknown columns and invalid scalar types with 0 application queries" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)
        user_class.table_metadata

        unknown_queries = adapter.count_queries do
          expect { user_class.where(bogus: 1) }
            .to raise_error(ValueRecord::UnknownColumnError, /bogus.*users/)
        end
        expect(unknown_queries).to eq(0)

        cast_queries = adapter.count_queries do
          expect { user_class.where(id: "not-a-number") }
            .to raise_error(ValueRecord::Types::CastError, /bigint.*id/)
        end
        expect(cast_queries).to eq(0)
      end
    end
  end

  describe "Querying configuration and inheritance" do
    it "inherits adapter and shared schema_cache from superclass, supports subclass overrides, and validates setters" do
      with_seeded_adapter do |adapter|
        base_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
        end
        base_class.adapter = adapter

        user_class = Class.new(base_class) do
          def self.name
            "User"
          end
        end
        post_class = Class.new(base_class) do
          def self.name
            "Post"
          end
        end

        expect(user_class.adapter).to equal(adapter)
        expect(user_class.schema_cache).to equal(base_class.schema_cache)
        expect(post_class.schema_cache).to equal(base_class.schema_cache)
        expect(user_class.type_registry).to equal(ValueRecord::Types.default_registry)

        expect(user_class.where(active: true).order(id: :asc).limit(1).to_a.map(&:id)).to eq([42])
        expect(post_class.where(published: true).order(id: :asc).limit(1).to_a.map(&:id)).to eq([1])

        TestSupport::TestDatabase.with_connection do |other_connection|
          other_adapter = ValueRecord::Adapter.from_connection(other_connection)
          post_class.adapter = other_adapter
          expect(post_class.adapter).to equal(other_adapter)
          expect(post_class.schema_cache).not_to equal(base_class.schema_cache)
          expect(user_class.adapter).to equal(adapter)
        end

        detached_class = Class.new(base_class) do
          table_name "users"
        end
        detached_class.adapter = nil
        expect(detached_class.adapter).to be_nil
        expect(detached_class.schema_cache).to be_nil
        expect(detached_class.query_executor).to be_nil
        expect(detached_class.predicate_builder).to be_nil
        expect { detached_class.table_metadata }.to raise_error(ValueRecord::ConfigurationError, /adapter|schema_cache/i)

        custom_pk_user = Class.new(base_class) do
          table_name "users"
          primary_key :email
        end
        expect(custom_pk_user.table_metadata.primary_key).to eq(:email)

        expect { user_class.adapter = Object.new }.to raise_error(ArgumentError, /execute/i)
        expect { user_class.schema_cache = Object.new }.to raise_error(ArgumentError, /fetch/i)
        expect { user_class.type_registry = Object.new }.to raise_error(ArgumentError, /for_column/i)
        expect { user_class.predicate_builder = Object.new }.to raise_error(ArgumentError, /build_from_hash/i)
        expect { ValueRecord::Relation::Executor.compile(Object.new) }.to raise_error(ArgumentError, /Relation/)
        expect { ValueRecord::Relation::Executor.new(model: user_class, adapter: Object.new) }.to raise_error(ArgumentError, /execute/i)
        expect { ValueRecord::Relation::Executor.new(model: user_class, adapter: adapter, schema_cache: Object.new) }.to raise_error(ArgumentError, /fetch/i)
        expect { ValueRecord::Relation::Executor.new(model: user_class, adapter: adapter, type_registry: Object.new) }.to raise_error(ArgumentError, /for_column/i)
      end
    end

    it "supports direct Relation.new(Model) using the model's adapter-backed defaults and respects explicit overrides" do
      with_seeded_adapter do |adapter|
        user_class = build_user_class(adapter: adapter)

        direct_relation = ValueRecord::Relation.new(user_class).where(active: true).order(id: :asc).limit(2)
        expect(direct_relation.to_a.map(&:id)).to eq([42, 43])

        no_executor_relation = ValueRecord::Relation.new(user_class, executor: nil)
        expect { no_executor_relation.to_a }.to raise_error(ValueRecord::ConfigurationError, /executor/i)
      end
    end
  end

  describe "isolation" do
    it "loads the full independent library, compiles SQL safely, and keeps pg, Rails, and Sequel unloaded", :isolation do
      script = <<~'RUBY'
        core_classes = [Object, String, Array, Hash, Integer, Symbol]
        snapshot = -> {
          core_classes.to_h do |klass|
            [klass, [klass.instance_methods(false).sort, klass.methods(false).sort]]
          end
        }

        before = snapshot.call
        require "value_record"

        expected_constants = [
          ValueRecord::Arel,
          ValueRecord::Associations,
          ValueRecord::Projection,
          ValueRecord::Querying,
          ValueRecord::Record,
          ValueRecord::Relation,
          ValueRecord::Relation::Executor,
          ValueRecord::Relation::PredicateBuilder,
          ValueRecord::RowMapper,
          ValueRecord::Schema,
          ValueRecord::Types,
          ValueRecord::ValueFreezer
        ]
        abort "Missing expected constants" if expected_constants.any?(&:nil?)

        user_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          table_name "users"
        end

        secret = "top-secret-bind@example.com"
        relation = user_class.where(email: secret, active: true).order(id: :asc).limit(2)
        sql = relation.to_sql
        expected_sql = 'SELECT "users".* FROM "users" WHERE "users"."email" = $1 AND "users"."active" = $2 ORDER BY "users"."id" ASC LIMIT 2'
        abort "Unexpected SQL: #{sql}" unless sql == expected_sql && sql.frozen?
        abort "Leaked secret bind value into SQL" if sql.include?("top-secret-bind")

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

    it "runs a full PostgreSQL read in a fresh Ruby process with zero Rails or Sequel gems loaded" do
      with_seeded_adapter do |_adapter|
        script = <<~'RUBY'
          require "value_record"
          require "support/test_database"

          class IsolatedUser < ValueRecord::Record
            extend ValueRecord::Querying
            table_name "users"
          end

          TestSupport::TestDatabase.with_connection do |connection|
            IsolatedUser.adapter = ValueRecord::Adapter.from_connection(connection)
            users = IsolatedUser.where(active: true).order(id: :asc).limit(2).to_a

            abort "Unexpected ids: #{users.map(&:id).inspect}" unless users.map(&:id) == [42, 43]
            abort "Expected frozen results" unless users.frozen? && users.all?(&:frozen?)
            abort "Expected clean persisted records" unless users.all? { |u| u.persisted? && u.changes.empty? }
          end

          abort "Defined top-level ::ActiveRecord" if defined?(::ActiveRecord)
          abort "Defined top-level ::Arel" if defined?(::Arel)

          forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
          leaked = $LOADED_FEATURES.select do |path|
            forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
          end
          abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
        RUBY

        _, stderr, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-Ispec", "-e", script)
        expect(status).to be_success, stderr
      end
    end
  end
end
