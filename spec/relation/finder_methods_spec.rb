# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation::FinderMethods do
  def build_model_class(adapter: nil, table: "users", class_name: "User", primary_key: :UNSET)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      define_singleton_method(:name) { class_name }
    end
    klass.table_name = table unless table.nil?
    klass.primary_key = primary_key unless primary_key.equal?(:UNSET)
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

  describe "exceptions" do
    it "preserves backwards compatibility for RecordNotFound and defines MissingPrimaryKeyError" do
      default_error = ValueRecord::RecordNotFound.new
      expect(default_error).to be_a(ValueRecord::Error)
      expect(default_error.message).to eq("ValueRecord::RecordNotFound")
      expect(default_error.model).to be_nil
      expect(default_error.primary_key).to be_nil
      expect(default_error.id).to be_nil

      message_error = ValueRecord::RecordNotFound.new("missing row")
      expect(message_error.message).to eq("missing row")
      expect(message_error.model).to be_nil
      expect(message_error.primary_key).to be_nil
      expect(message_error.id).to be_nil

      rich_error = ValueRecord::RecordNotFound.new(
        "Couldn't find User",
        model: "User",
        primary_key: :id,
        id: 999
      )
      expect(rich_error.message).to eq("Couldn't find User")
      expect(rich_error.model).to eq("User")
      expect(rich_error.primary_key).to eq(:id)
      expect(rich_error.id).to eq(999)

      missing_pk_error = ValueRecord::MissingPrimaryKeyError.new("no pk")
      expect(missing_pk_error).to be_a(ValueRecord::Error)
      expect(missing_pk_error.message).to eq("no pk")
    end
  end

  describe "#find" do
    it "finds a single record by primary key with 1 warm LIMIT 1 query and supports typed string coercion" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        capture = adapter.capture_queries(include_schema: true) do
          user_class.find(42)
        end

        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)
        expect(capture.application_events.first.category).to eq(:select)
        expect(capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."id" = $1 LIMIT 1'
        )
        expect(capture.application_events.first.bind_count).to eq(1)

        user = capture.result
        expect(user).to be_instance_of(user_class).and be_frozen
        expect(user.id).to eql(42)
        expect(user.first_name).to eq("Sam")
        expect(user.changes).to eq({}).and be_frozen

        cast_capture = adapter.capture_queries do
          user_class.find("42")
        end
        expect(cast_capture.application_events.size).to eq(1)
        expect(cast_capture.result).to eq(user)
        # Also works across other tables (companies, posts).
        company_class = build_model_class(adapter: adapter, table: "companies", class_name: "Company")
        post_class = build_model_class(adapter: adapter, table: "posts", class_name: "Post")
        expect(company_class.find(2).name).to eq("Oak Studio")
        expect(post_class.where(published: true).find(3).title).to eq("News")
        expect(post_class.where(published: true).first.id).to eql(1)
        expect(company_class.find_by!(slug: "field-labs").active).to be(false)
      end
    end

    it "raises RecordNotFound on missing ID, scoped misses, and limit(0) without leaking values" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        miss_capture = adapter.capture_queries do
          expect { user_class.find(999_999) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.primary_key).to eq(:id)
            expect(error.id).to eq(999_999)
            expect(error.message).not_to include("999999")
          end
        end
        expect(miss_capture.application_events.size).to eq(1)
        expect(miss_capture.application_events.first.sql).to include("LIMIT 1")

        # User 44 is inactive in fixtures.
        scoped_capture = adapter.capture_queries do
          expect { user_class.where(active: true).find(44) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.primary_key).to eq(:id)
            expect(error.id).to eq(44)
          end
        end
        expect(scoped_capture.application_events.size).to eq(1)
        expect(scoped_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."id" = $2 LIMIT 1'
        )

        # User 42 is active, so scoped find succeeds.
        expect(user_class.where(active: true).find(42).id).to eq(42)

        # limit(0) must never be overridden by limit(1).
        zero_limit_capture = adapter.capture_queries do
          expect { user_class.limit(0).find(42) }.to raise_error(ValueRecord::RecordNotFound)
        end
        expect(zero_limit_capture.application_events.size).to eq(1)
        expect(zero_limit_capture.application_events.first.sql).to include("LIMIT 0")
      end
    end

    it "rejects nil or missing ID with RecordNotFound and zero SQL queries, and rejects invalid arguments" do
      with_seeded_adapter do |adapter|
        # Fresh model with cold schema cache to ensure 0 queries total (including schema).
        user_class = build_model_class(adapter: adapter)

        nil_queries = adapter.count_queries(include_schema: true) do
          expect { user_class.find(nil) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.id).to be_nil
          end
        end
        expect(nil_queries).to eq(0)

        missing_arg_queries = adapter.count_queries(include_schema: true) do
          expect { user_class.find }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.id).to be_nil
          end
        end
        expect(missing_arg_queries).to eq(0)

        user_class.table_metadata
        sam = user_class.find(42)

        bad_type_queries = adapter.count_queries do
          expect { user_class.find("not-a-number") }.to raise_error(ValueRecord::Types::CastError)
          expect { user_class.find(42, 43) }.to raise_error(ArgumentError)
          expect { user_class.find([42, 43]) }.to raise_error(ArgumentError)
          expect { user_class.find(sam) }.to raise_error(ArgumentError)
        end
        expect(bad_type_queries).to eq(0)
      end
    end
  end

  describe "#find_by and #find_by!" do
    it "returns the first matching record with LIMIT 1 and no implicit ORDER BY, preserving scopes and explicit order" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        capture = adapter.capture_queries(include_schema: true) do
          user_class.find_by(email: "sam@example.com")
        end
        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)
        expect(capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."email" = $1 LIMIT 1'
        )
        expect(capture.application_events.first.sql).not_to include("ORDER BY")
        expect(capture.result).to be_instance_of(user_class).and be_frozen
        expect(capture.result.id).to eql(42)

        # Two users have first_name "Alex" (id 43 active: true, id 44 active: false).
        scoped_hit = user_class.where(active: false).find_by(first_name: "Alex")
        expect(scoped_hit.id).to eql(44)

        ordered_capture = adapter.capture_queries do
          user_class.order(id: :desc).find_by(first_name: "Alex")
        end
        expect(ordered_capture.application_events.size).to eq(1)
        expect(ordered_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."first_name" = $1 ORDER BY "users"."id" DESC LIMIT 1'
        )
        expect(ordered_capture.result.id).to eql(44)

        # Empty hash matches the first row without implicit ordering.
        empty_hash_capture = adapter.capture_queries do
          user_class.find_by({})
        end
        expect(empty_hash_capture.application_events.size).to eq(1)
        expect(empty_hash_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" LIMIT 1'
        )
        expect(empty_hash_capture.result).to be_instance_of(user_class).and be_frozen

        # Bang variant succeeds on hit with LIMIT 1 and no implicit ORDER BY.
        bang_capture = adapter.capture_queries do
          user_class.find_by!(email: "alex@example.com")
        end
        expect(bang_capture.application_events.size).to eq(1)
        expect(bang_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."email" = $1 LIMIT 1'
        )
        expect(bang_capture.result.id).to eql(43)
      end
    end

    it "returns nil or raises RecordNotFound without leaking bind values on misses and limit(0)" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        secret_email = "secret-missing-token@example.com"

        miss_capture = adapter.capture_queries do
          user_class.find_by(email: secret_email)
        end
        expect(miss_capture.application_events.size).to eq(1)
        expect(miss_capture.application_events.first.sql).to include("LIMIT 1")
        expect(miss_capture.result).to be_nil

        bang_miss_capture = adapter.capture_queries do
          expect { user_class.find_by!(email: secret_email) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.model).to eq("User")
            expect(error.message).not_to include(secret_email)
            expect(error.message).not_to include("secret-missing-token")
          end
        end
        expect(bang_miss_capture.application_events.size).to eq(1)
        expect(bang_miss_capture.application_events.first.sql).to include("LIMIT 1")

        # limit(0) stays LIMIT 0 and returns nil / raises RecordNotFound.
        zero_capture = adapter.capture_queries do
          user_class.limit(0).find_by(email: "sam@example.com")
        end
        expect(zero_capture.application_events.size).to eq(1)
        expect(zero_capture.application_events.first.sql).to include("LIMIT 0")
        expect(zero_capture.result).to be_nil

        expect { user_class.limit(0).find_by!(email: "sam@example.com") }
          .to raise_error(ValueRecord::RecordNotFound)
      end
    end

    it "rejects zero-argument calls with ArgumentError and zero queries" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)

        queries = adapter.count_queries(include_schema: true) do
          expect { user_class.find_by }.to raise_error(ArgumentError)
          expect { user_class.find_by! }.to raise_error(ArgumentError)
          expect { user_class.all.find_by }.to raise_error(ArgumentError)
          expect { user_class.all.find_by! }.to raise_error(ArgumentError)
        end
        expect(queries).to eq(0)
      end
    end
  end

  describe "#first and #first!" do
    it "orders implicitly by primary key ASC with LIMIT 1 / LIMIT N when unordered" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        single_capture = adapter.capture_queries(include_schema: true) do
          user_class.first
        end
        expect(single_capture.schema_events).to be_empty
        expect(single_capture.application_events.size).to eq(1)
        expect(single_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" ORDER BY "users"."id" ASC LIMIT 1'
        )
        expect(single_capture.result).to be_instance_of(user_class).and be_frozen
        expect(single_capture.result.id).to eql(42)

        # first(nil) behaves identically to first with no argument.
        expect(user_class.first(nil)).to eq(single_capture.result)

        bang_capture = adapter.capture_queries do
          user_class.first!
        end
        expect(bang_capture.application_events.size).to eq(1)
        expect(bang_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" ORDER BY "users"."id" ASC LIMIT 1'
        )
        expect(bang_capture.result.id).to eql(42)

        many_capture = adapter.capture_queries do
          user_class.first(2)
        end
        expect(many_capture.application_events.size).to eq(1)
        expect(many_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" ORDER BY "users"."id" ASC LIMIT 2'
        )
        expect(many_capture.result).to be_frozen
        expect(many_capture.result).to all(be_instance_of(user_class).and(be_frozen))
        expect(many_capture.result.map(&:id)).to eq([42, 43])
      end
    end

    it "preserves explicit ordering and existing filters without appending an implicit PK order" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        desc_capture = adapter.capture_queries do
          user_class.order(id: :desc).first
        end
        expect(desc_capture.application_events.size).to eq(1)
        expect(desc_capture.application_events.first.sql).to eq(
          'SELECT "users".* FROM "users" ORDER BY "users"."id" DESC LIMIT 1'
        )
        expect(desc_capture.result.id).to eql(46)

        desc_bang = user_class.order(id: :desc).first!
        expect(desc_bang.id).to eql(46)

        scoped_ordered_many = user_class.where(active: true).where.not(email: nil).order(id: :desc).first(2)
        expect(scoped_ordered_many.map(&:id)).to eq([46, 43])
      end
    end

    it "handles scoped misses, limit(0), limit capping, first(0), and invalid arguments" do
      with_seeded_adapter do |adapter|
        user_class = build_model_class(adapter: adapter)
        user_class.table_metadata

        missing_rel = user_class.where(email: "missing@example.com")
        expect(missing_rel.first).to be_nil
        expect { missing_rel.first! }.to raise_error(ValueRecord::RecordNotFound) do |error|
          expect(error.model).to eq("User")
          expect(error.message).not_to include("missing@example.com")
        end
        expect(missing_rel.first(2)).to eq([]).and be_frozen

        zero_single = adapter.capture_queries do
          user_class.limit(0).first
        end
        expect(zero_single.application_events.size).to eq(1)
        expect(zero_single.application_events.first.sql).to include("LIMIT 0")
        expect(zero_single.result).to be_nil

        expect { user_class.limit(0).first! }.to raise_error(ValueRecord::RecordNotFound)

        zero_many = adapter.capture_queries do
          user_class.limit(0).first(3)
        end
        expect(zero_many.application_events.size).to eq(1)
        expect(zero_many.application_events.first.sql).to include("LIMIT 0")
        expect(zero_many.result).to eq([]).and be_frozen

        expect(user_class.first(0)).to eq([]).and be_frozen

        capped_capture = adapter.capture_queries do
          user_class.limit(1).first(3)
        end
        expect(capped_capture.application_events.size).to eq(1)
        expect(capped_capture.application_events.first.sql).to include("LIMIT 1")
        expect(capped_capture.result.map(&:id)).to eq([42])

        smaller_n_capture = adapter.capture_queries do
          user_class.limit(4).first(2)
        end
        expect(smaller_n_capture.application_events.size).to eq(1)
        expect(smaller_n_capture.application_events.first.sql).to include("LIMIT 2")
        expect(smaller_n_capture.result.map(&:id)).to eq([42, 43])

        invalid_queries = adapter.count_queries do
          expect { user_class.first(-1) }.to raise_error(ArgumentError)
          expect { user_class.first("2") }.to raise_error(ArgumentError)
          expect { user_class.first(1.5) }.to raise_error(ArgumentError)
          expect { user_class.first(true) }.to raise_error(ArgumentError)
        end
        expect(invalid_queries).to eq(0)

        # Unbounded or larger limit still narrows single-row first to LIMIT 1.
        narrowed_capture = adapter.capture_queries do
          user_class.limit(5).first
        end
        expect(narrowed_capture.application_events.size).to eq(1)
        expect(narrowed_capture.application_events.first.sql).to include("LIMIT 1")
        expect(narrowed_capture.result.id).to eql(42)
      end
    end
  end

  describe "keyless tables/views and custom primary keys" do
    it "raises MissingPrimaryKeyError on keyless views and tables for find and unordered first/first!, while allowing explicit order and find_by" do
      with_seeded_adapter do |adapter, connection|
        connection.exec("SET client_min_messages TO warning")
        connection.exec("CREATE OR REPLACE VIEW finder_active_users_view AS SELECT id, email, first_name FROM users WHERE active = true")
        connection.exec("DROP TABLE IF EXISTS finder_audit_events")
        connection.exec("CREATE TABLE finder_audit_events (seq integer NOT NULL, event_name text NOT NULL)")
        connection.exec("INSERT INTO finder_audit_events (seq, event_name) VALUES (2, 'second'), (1, 'first')")

        view_class = build_model_class(adapter: adapter, table: "finder_active_users_view", class_name: "ActiveUserView")
        view_class.table_metadata

        view_app_queries = adapter.count_queries do
          expect { view_class.find(42) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { view_class.first }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { view_class.first(2) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { view_class.first! }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(view_app_queries).to eq(0)

        expect(view_class.order(:id).first.id).to eql(42)
        expect(view_class.order(id: :desc).first!.id).to eql(46)
        expect(view_class.order(:id).first(2).map(&:id)).to eq([42, 43])
        expect(view_class.find_by(email: "sam@example.com").id).to eql(42)
        expect(view_class.find_by!(email: "alex@example.com").id).to eql(43)
        expect(view_class.find_by(email: "nope@example.com")).to be_nil

        table_class = build_model_class(adapter: adapter, table: "finder_audit_events", class_name: "AuditEvent")
        table_class.table_metadata

        table_app_queries = adapter.count_queries do
          expect { table_class.find(1) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { table_class.first }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { table_class.first! }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(table_app_queries).to eq(0)

        expect(table_class.order(:seq).first.event_name).to eq("first")
        expect(table_class.find_by(event_name: "second").seq).to eql(2)

        # Explicitly disabling primary_key on a keyed table also raises MissingPrimaryKeyError with 0 queries.
        disabled_pk_class = build_model_class(adapter: adapter, table: "users", class_name: "DisabledPkUser", primary_key: false)
        disabled_queries = adapter.count_queries(include_schema: true) do
          expect { disabled_pk_class.find(42) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { disabled_pk_class.find(nil) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { disabled_pk_class.first }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { disabled_pk_class.first! }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(disabled_queries).to eq(0)
        expect(disabled_pk_class.order(:id).first.id).to eql(42)
        expect(disabled_pk_class.find_by(email: "sam@example.com").id).to eql(42)
      ensure
        connection.exec("DROP VIEW IF EXISTS finder_active_users_view")
        connection.exec("DROP TABLE IF EXISTS finder_audit_events")
      end
    end

    it "uses non-id database primary keys and explicit model primary_key overrides for find and implicit first" do
      with_seeded_adapter do |adapter, connection|
        connection.exec("SET client_min_messages TO warning")
        connection.exec("DROP TABLE IF EXISTS finder_feature_flags")
        connection.exec("CREATE TABLE finder_feature_flags (code text PRIMARY KEY, label text NOT NULL)")
        connection.exec("INSERT INTO finder_feature_flags (code, label) VALUES ('beta', 'Beta'), ('alpha', 'Alpha')")

        flag_class = build_model_class(adapter: adapter, table: "finder_feature_flags", class_name: "FeatureFlag")
        flag_class.table_metadata

        find_capture = adapter.capture_queries do
          flag_class.find("beta")
        end
        expect(find_capture.application_events.first.sql).to eq(
          'SELECT "finder_feature_flags".* FROM "finder_feature_flags" WHERE "finder_feature_flags"."code" = $1 LIMIT 1'
        )
        expect(find_capture.result.label).to eq("Beta")

        first_capture = adapter.capture_queries do
          flag_class.first
        end
        expect(first_capture.application_events.first.sql).to eq(
          'SELECT "finder_feature_flags".* FROM "finder_feature_flags" ORDER BY "finder_feature_flags"."code" ASC LIMIT 1'
        )
        expect(first_capture.result.code).to eq("alpha")

        email_user_class = build_model_class(adapter: adapter, table: "users", class_name: "EmailUser", primary_key: :email)
        expect(email_user_class.find("sam@example.com").id).to eql(42)
        expect(email_user_class.first.email).to eq("alex@example.com")
      ensure
        connection.exec("DROP TABLE IF EXISTS finder_feature_flags")
      end
    end
  end

  describe "pure-Ruby custom executor and Relation immutability" do
    it "resolves model primary_key without an adapter and never mutates shared relations across finder calls" do
      user_class = build_model_class(adapter: nil, table: "users", class_name: "User")
      user_class.fields :id, :email, :active

      sam = user_class.new(id: 42, email: "sam@example.com", active: true)
      executed_sql = []
      executor = ->(relation) {
        executed_sql << relation.to_sql
        [sam]
      }

      base = ValueRecord::Relation.new(user_class, executor: executor).where(active: true)
      initial_where = base.where_clause
      initial_orders = base.order_values
      initial_limit = base.limit_value

      expect(base.find(42)).to equal(sam)
      expect(base.find_by(email: "sam@example.com")).to equal(sam)
      expect(base.find_by!(email: "sam@example.com")).to equal(sam)
      expect(base.first).to equal(sam)
      expect(base.first!).to equal(sam)
      expect(base.first(2)).to eq([sam]).and be_frozen

      expect(base).to be_frozen
      expect(base.where_clause).to eq(initial_where)
      expect(base.order_values).to eq(initial_orders)
      expect(base.limit_value).to eq(initial_limit)

      expect(executed_sql).to eq([
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."id" = $2 LIMIT 1',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" = $2 LIMIT 1',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 AND "users"."email" = $2 LIMIT 1',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC LIMIT 1',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC LIMIT 1',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC LIMIT 2'
      ])

      plain_model = Class.new do
        def self.name
          "PlainModel"
        end

        def self.table_name
          "plain_models"
        end
      end
      plain_rel = ValueRecord::Relation.new(plain_model, executor: ->(_rel) { [] })
      expect { plain_rel.find(1) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
      expect { plain_rel.first }.to raise_error(ValueRecord::MissingPrimaryKeyError)
      expect(plain_rel.order(:id).first).to be_nil
      expect(plain_rel.find_by(id: 1)).to be_nil
    end
  end

  describe "isolation" do
    it "loads ValueRecord::Relation::FinderMethods and errors without pg, Rails, ActiveRecord, ActiveSupport, or Sequel", :isolation do
      script = <<~'RUBY'
        require "value_record"

        expected = [
          ValueRecord::Relation::FinderMethods,
          ValueRecord::RecordNotFound,
          ValueRecord::MissingPrimaryKeyError
        ]
        abort "Missing expected finder constants" if expected.any?(&:nil?)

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
