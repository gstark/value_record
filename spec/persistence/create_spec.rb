# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"
require "value_record/record"

RSpec.describe ValueRecord::Persistence do
  describe "isolation", :isolation do
    it "loads value_record/persistence without pg, Rails, ActiveRecord, ActiveSupport, or Sequel" do
      script = <<~'RUBY'
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
        expect(status).to be_success, stderr
      end
    end
  end

  describe ".create!" do
    def with_test_adapter
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection do |connection|
        TestSupport::Fixtures.seed!(connection)
        connection.exec("BEGIN")
        begin
          yield ValueRecord::Adapter.from_connection(connection), connection
        ensure
          connection.exec("ROLLBACK")
        end
      end
    end

    def build_model(table_name:, adapter: nil, schema_cache: nil, type_registry: nil)
      klass = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying
        extend ValueRecord::Persistence
      end
      klass.table_name = table_name unless table_name.nil?
      klass.adapter = adapter unless adapter.nil?
      klass.schema_cache = schema_cache unless schema_cache.nil?
      klass.type_registry = type_registry unless type_registry.nil?
      klass
    end

    it "inserts a record with integer identity and DB defaults in one query without reload or callbacks" do
      with_test_adapter do |adapter|
        user_class = build_model(table_name: :users, adapter:)
        # Warm schema cache once so the measured create! executes only the INSERT ... RETURNING *.
        user_class.schema_cache.fetch(:users)

        capture = adapter.capture_queries(include_schema: true) do
          user_class.create!(first_name: "Nora", last_name: "Chen", email: "nora@example.com")
        end

        user = capture.result
        expect(user).to be_instance_of(user_class).and be_frozen
        expect(user).to be_persisted
        expect(user).not_to be_new_record
        expect(user.changes).to eq({})
        expect(user).not_to be_changed
        expect(user.id).to be_an(Integer).and be > 46
        expect(user.first_name).to eq("Nora").and be_frozen
        expect(user.last_name).to eq("Chen").and be_frozen
        expect(user.email).to eq("nora@example.com").and be_frozen
        expect(user.company_id).to be_nil
        expect(user.active).to be(true)
        expect(user.lock_version).to eq(0)
        expect(user.bio).to be_nil
        expect(user.created_at).to be_a(Time).and be_utc.and be_frozen
        expect(user.updated_at).to be_a(Time).and be_utc.and be_frozen

        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)
        expect(capture.application_events.first.category).to eq(:insert)
        expect(capture.application_events.first.sql).to eq(
          'INSERT INTO "users" ("first_name", "last_name", "email") VALUES ($1, $2, $3) RETURNING *'
        )
        expect(capture.application_events.first.bind_count).to eq(3)

        %i[save save! reload destroy destroy!].each do |method_name|
          expect(user).not_to respond_to(method_name)
        end
        %i[before_create after_create before_save after_save].each do |callback_name|
          expect(user_class).not_to respond_to(callback_name)
        end
      end
    end

    it "caches schema metadata per adapter across repeated create! calls and supports subclass inheritance" do
      with_test_adapter do |adapter|
        base_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          extend ValueRecord::Persistence
        end
        base_class.adapter = adapter

        user_class = Class.new(base_class)
        user_class.table_name = :users

        company_class = Class.new(base_class)
        company_class.table_name = :companies

        expect(user_class.adapter).to equal(adapter)
        expect(user_class.schema_cache).to equal(company_class.schema_cache)
        expect(user_class.type_registry).to equal(ValueRecord::Types.default_registry)

        first_capture = adapter.capture_queries(include_schema: true) do
          user_class.create!(first_name: "First", last_name: "User")
        end
        second_capture = adapter.capture_queries(include_schema: true) do
          user_class.create!(first_name: "Second", last_name: "User")
        end

        expect(first_capture.schema_events.size).to eq(1)
        expect(first_capture.application_events.size).to eq(1)
        expect(second_capture.schema_events).to be_empty
        expect(second_capture.application_events.size).to eq(1)
        expect(second_capture.result.id).to eq(first_capture.result.id + 1)

        # Subclass overrides work independently without affecting the parent.
        other_adapter = instance_double(ValueRecord::Adapter, execute: nil)
        custom_cache = ValueRecord::Schema::Cache.for_adapter(adapter)
        custom_registry = ValueRecord::Types.default_registry.register(
          codec: ValueRecord::Types::TextCodec.new(:text),
          type_name: :text,
          oid: 25
        )

        overridden_class = Class.new(base_class)
        overridden_class.adapter = other_adapter
        expect(overridden_class.adapter).to equal(other_adapter)
        expect(overridden_class.schema_cache).not_to equal(base_class.schema_cache)
        expect(base_class.adapter).to equal(adapter)

        overridden_class.schema_cache = custom_cache
        overridden_class.type_registry = custom_registry
        expect(overridden_class.schema_cache).to equal(custom_cache)
        expect(overridden_class.type_registry).to equal(custom_registry)

        # Explicit nil clears subclass override cleanly.
        cleared_class = Class.new(base_class)
        cleared_class.adapter = nil
        cleared_class.table_name = :users
        expect(cleared_class.adapter).to be_nil
        expect(cleared_class.schema_cache).to be_nil
        expect { cleared_class.create!(first_name: "No", last_name: "Adapter") }
          .to raise_error(ValueRecord::ConfigurationError, /adapter/)
      end
    end

    it "works without Querying when table_name is defined and raises ConfigurationError when missing" do
      with_test_adapter do |adapter|
        standalone_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Persistence

          def self.table_name
            "companies"
          end
        end
        standalone_class.adapter = adapter

        company = standalone_class.create!(name: "River Books", slug: "river-books")
        expect(company).to be_instance_of(standalone_class).and be_persisted.and be_frozen
        expect(company.name).to eq("River Books")
        expect(company.slug).to eq("river-books")
        expect(company.active).to be(true)

        no_table_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Persistence
        end
        no_table_class.adapter = adapter

        capture = adapter.capture_queries(include_schema: true) do
          expect { no_table_class.create!(name: "Missing") }
            .to raise_error(ValueRecord::ConfigurationError, /table_name/)
        end
        expect(capture.count).to eq(0)

        anonymous_querying_class = Class.new(ValueRecord::Record) do
          extend ValueRecord::Querying
          extend ValueRecord::Persistence
        end
        anonymous_querying_class.adapter = adapter

        expect { anonymous_querying_class.create!(name: "Anonymous") }
          .to raise_error(ValueRecord::ConfigurationError, /table_name/)

        expect { no_table_class.adapter = "invalid" }.to raise_error(ArgumentError, /adapter/)
        expect { no_table_class.schema_cache = "invalid" }.to raise_error(ArgumentError, /schema_cache/)
        expect { no_table_class.type_registry = "invalid" }.to raise_error(ArgumentError, /type_registry/)
      end
    end

    it "emits DEFAULT VALUES RETURNING * with zero binds for empty inserts and does not mutate caller inputs" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE default_profiles (
            id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
            role text DEFAULT 'guest',
            active boolean NOT NULL DEFAULT true,
            created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
          )
        SQL

        profile_class = build_model(table_name: :default_profiles, adapter:)
        profile_class.schema_cache.fetch(:default_profiles)

        empty_capture = adapter.capture_queries(include_schema: true) { profile_class.create! }
        hash_capture = adapter.capture_queries(include_schema: true) { profile_class.create!({}) }

        [empty_capture, hash_capture].each do |capture|
          record = capture.result
          expect(record).to be_instance_of(profile_class).and be_persisted.and be_frozen
          expect(record.changes).to eq({})
          expect(record.id).to be_an(Integer).and be >= 1
          expect(record.role).to eq("guest").and be_frozen
          expect(record.active).to be(true)
          expect(record.created_at).to be_a(Time).and be_utc.and be_frozen

          expect(capture.schema_events).to be_empty
          expect(capture.application_events.size).to eq(1)
          expect(capture.application_events.first.sql).to eq(
            'INSERT INTO "default_profiles" DEFAULT VALUES RETURNING *'
          )
          expect(capture.application_events.first.bind_count).to eq(0)
        end

        mutable_role = +"editor"
        input_hash = {"role" => mutable_role}
        created = profile_class.create!(input_hash)
        expect(created.role).to eq("editor").and be_frozen
        expect(input_hash).not_to be_frozen
        expect(input_hash).to eq({"role" => "editor"})
        expect(mutable_role).not_to be_frozen
        mutable_role << "-mutated"
        expect(created.role).to eq("editor")
      end
    end

    it "distinguishes omitted columns (DB default) from explicit nil (SQL NULL overriding default)" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE member_profiles (
            id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
            role text DEFAULT 'guest',
            bio text DEFAULT 'n/a'
          )
        SQL

        profile_class = build_model(table_name: :member_profiles, adapter:)
        profile_class.schema_cache.fetch(:member_profiles)

        omitted_capture = adapter.capture_queries(include_schema: true) do
          profile_class.create!(bio: "Writer")
        end
        expect(omitted_capture.result.role).to eq("guest")
        expect(omitted_capture.result.bio).to eq("Writer")
        expect(omitted_capture.application_events.first.sql).to eq(
          'INSERT INTO "member_profiles" ("bio") VALUES ($1) RETURNING *'
        )
        expect(omitted_capture.application_events.first.bind_count).to eq(1)

        explicit_nil_capture = adapter.capture_queries(include_schema: true) do
          profile_class.create!(role: nil, bio: nil)
        end
        expect(explicit_nil_capture.result.role).to be_nil
        expect(explicit_nil_capture.result.bio).to be_nil
        expect(explicit_nil_capture.application_events.first.sql).to eq(
          'INSERT INTO "member_profiles" ("role", "bio") VALUES ($1, $2) RETURNING *'
        )
        expect(explicit_nil_capture.application_events.first.bind_count).to eq(2)
      end
    end

    it "populates generated UUID primary keys and accepts explicit UUID, BY DEFAULT identity, and timestamp overrides" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE uuid_documents (
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            title text NOT NULL DEFAULT 'untitled',
            created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
          )
        SQL

        document_class = build_model(table_name: :uuid_documents, adapter:)
        document_class.schema_cache.fetch(:uuid_documents)

        generated = document_class.create!(title: "Auto UUID")
        expect(generated).to be_persisted.and be_frozen
        expect(generated.id).to match(/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/).and be_frozen
        expect(generated.title).to eq("Auto UUID")
        expect(generated.created_at).to be_a(Time).and be_utc
        expect(document_class.primary_key).to eq(:id)

        explicit_uuid = "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11"
        explicit_time = Time.utc(2024, 6, 15, 9, 30, 0)
        supplied = document_class.create!(id: explicit_uuid, title: "Explicit UUID", created_at: explicit_time)
        expect(supplied.id).to eq(explicit_uuid.downcase).and be_frozen
        expect(supplied.created_at).to eq(explicit_time).and be_utc
        expect(supplied.changes).to eq({})

        user_class = build_model(table_name: :users, adapter:)
        explicit_user = user_class.create!(
          id: 9999,
          first_name: "Explicit",
          last_name: "Identity",
          created_at: explicit_time
        )
        expect(explicit_user.id).to eq(9999)
        expect(explicit_user.created_at).to eq(explicit_time)
      end
    end

    it "populates GENERATED ALWAYS identity and stored generated columns while rejecting explicit assignment with zero SQL" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE generated_people (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            first_name text NOT NULL,
            last_name text NOT NULL,
            full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED,
            created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
          )
        SQL

        person_class = build_model(table_name: :generated_people, adapter:)
        person_class.schema_cache.fetch(:generated_people)

        capture = adapter.capture_queries(include_schema: true) do
          person_class.create!(first_name: "Ada", last_name: "Lovelace")
        end

        person = capture.result
        expect(person).to be_persisted.and be_frozen
        expect(person.id).to eq(1)
        expect(person.full_name).to eq("Ada Lovelace").and be_frozen
        expect(person.created_at).to be_a(Time).and be_utc
        expect(capture.schema_events).to be_empty
        expect(capture.application_events.size).to eq(1)

        stored_error_capture = adapter.capture_queries(include_schema: true) do
          expect {
            person_class.create!(first_name: "Grace", last_name: "Hopper", full_name: "Forged")
          }.to raise_error(ArgumentError, /generated.*full_name|full_name.*generated/i)
        end
        expect(stored_error_capture.count).to eq(0)

        identity_error_capture = adapter.capture_queries(include_schema: true) do
          expect {
            person_class.create!(id: 99, first_name: "Grace", last_name: "Hopper")
          }.to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*id|id.*GENERATED ALWAYS AS IDENTITY/)
        end
        expect(identity_error_capture.count).to eq(0)
      end
    end

    it "casts and binds typed parameters safely and rejects invalid inputs with zero application queries" do
      with_test_adapter do |adapter|
        user_class = build_model(table_name: :users, adapter:)
        user_class.schema_cache.fetch(:users)

        payload = "'); DROP TABLE users; -- $1"
        capture = adapter.capture_queries(include_schema: true) do
          user_class.create!(
            first_name: payload,
            last_name: "O'Reilly",
            lock_version: "7",
            active: false
          )
        end
        created = capture.result
        expect(created.first_name).to eq(payload)
        expect(created.last_name).to eq("O'Reilly")
        expect(created.lock_version).to eq(7)
        expect(created.active).to be(false)
        expect(capture.application_events.first.sql).not_to include("DROP TABLE")
        expect(capture.application_events.first.sql).not_to include("O'Reilly")
        expect(capture.application_events.first.bind_count).to eq(4)

        invalid_capture = adapter.capture_queries(include_schema: true) do
          expect {
            user_class.create!(first_name: "Bad", last_name: "Column", nonexistent: 1)
          }.to raise_error(ArgumentError, /Unknown column :nonexistent/)

          expect {
            user_class.create!({:first_name => "A", "first_name" => "B", :last_name => "C"})
          }.to raise_error(ArgumentError, /Duplicate attribute key: :first_name/)

          expect {
            user_class.create!({123 => "A"})
          }.to raise_error(ArgumentError, /String or Symbol/)

          expect {
            user_class.create!({"" => "A"})
          }.to raise_error(ArgumentError, /cannot be empty/)

          expect {
            user_class.create!({"": "A"})
          }.to raise_error(ArgumentError, /cannot be empty/)

          expect {
            user_class.create!({first_name: "A"}, last_name: "B")
          }.to raise_error(ArgumentError, /both positional attributes and keyword arguments/)

          expect {
            user_class.create!({}, first_name: "A")
          }.to raise_error(ArgumentError, /both positional attributes and keyword arguments/)

          [nil, "first_name", 123, [[:first_name, "A"]]].each do |invalid_arg|
            expect { user_class.create!(invalid_arg) }.to raise_error(ArgumentError, /Expected a Hash/)
          end

          expect {
            user_class.create!(first_name: "Bad", last_name: "Type", lock_version: "not-an-int")
          }.to raise_error(ValueRecord::Types::CastError) { |error|
            expect(error.field).to eq(:lock_version)
          }

          expect {
            user_class.create!(first_name: "Out", last_name: "Range", lock_version: 99_999_999_999)
          }.to raise_error(ValueRecord::Types::RangeError) { |error|
            expect(error.field).to eq(:lock_version)
          }
        end
        expect(invalid_capture.application_events).to be_empty
      end
    end

    it "uses a custom type_registry for binding and decoding RETURNING * rows" do
      with_test_adapter do |adapter|
        trimming_codec = Class.new(ValueRecord::Types::TextCodec) do
          private

          def convert(value)
            converted = super
            converted&.strip
          end
        end.new(:text)

        custom_registry = ValueRecord::Types.default_registry.register(
          codec: trimming_codec,
          type_name: :text,
          oid: 25
        )
        user_class = build_model(table_name: :users, adapter:, type_registry: custom_registry)

        user = user_class.create!(first_name: "  Maya  ", last_name: "  Lin  ")
        expect(user.first_name).to eq("Maya").and be_frozen
        expect(user.last_name).to eq("Lin").and be_frozen
      end
    end

    it "propagates constraint violations without leaking binds and leaves the adapter usable for subsequent creates" do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection do |connection|
        TestSupport::Fixtures.seed!(connection)
        adapter = ValueRecord::Adapter.from_connection(connection)
        user_class = build_model(table_name: :users, adapter:)
        user_class.schema_cache.fetch(:users)

        # UniqueViolation
        duplicate_email = "sam@example.com"
        expect {
          user_class.create!(first_name: "Dup", last_name: "User", email: duplicate_email)
        }.to raise_error(ValueRecord::UniqueViolation) { |error|
          expect(error.sqlstate).to eq("23505")
          expect(error.constraint_name).to eq("users_email_key")
          expect(error.message).not_to include(duplicate_email)
          expect(error.inspect).not_to include(duplicate_email)
        }

        # Subsequent create! succeeds cleanly on the same adapter.
        after_unique = user_class.create!(first_name: "After", last_name: "Unique", email: "after-unique@example.com")
        expect(after_unique).to be_persisted
        expect(after_unique.email).to eq("after-unique@example.com")

        # NotNullViolation (omitted NOT NULL column and explicit nil)
        secret_last_name = "SecretNotNullSentinel9876"
        expect {
          user_class.create!(last_name: secret_last_name)
        }.to raise_error(ValueRecord::NotNullViolation) { |error|
          expect(error.sqlstate).to eq("23502")
          expect(error.message).not_to include(secret_last_name)
        }
        expect {
          user_class.create!(first_name: nil, last_name: secret_last_name)
        }.to raise_error(ValueRecord::NotNullViolation) { |error|
          expect(error.sqlstate).to eq("23502")
          expect(error.message).not_to include(secret_last_name)
        }

        # ForeignKeyViolation
        expect {
          user_class.create!(first_name: "Orphan", last_name: "User", company_id: 999_999)
        }.to raise_error(ValueRecord::ForeignKeyViolation) { |error|
          expect(error.sqlstate).to eq("23503")
          expect(error.message).not_to include("999999")
        }

        # CheckViolation
        connection.exec(<<~SQL)
          CREATE TABLE checked_items (
            id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
            quantity integer NOT NULL CHECK (quantity >= 0)
          )
        SQL
        item_class = build_model(table_name: :checked_items, adapter:)
        expect {
          item_class.create!(quantity: -42)
        }.to raise_error(ValueRecord::CheckViolation) { |error|
          expect(error.sqlstate).to eq("23514")
          expect(error.message).not_to include("-42")
        }

        # Subsequent create! on both models succeeds cleanly.
        valid_item = item_class.create!(quantity: 5)
        expect(valid_item).to be_persisted.and be_frozen
        expect(valid_item.quantity).to eq(5)

        valid_user = user_class.create!(first_name: "Final", last_name: "User", email: "final@example.com")
        expect(valid_user).to be_persisted.and be_frozen
        expect(valid_user.email).to eq("final@example.com")
      ensure
        connection.exec("DROP TABLE IF EXISTS checked_items")
        TestSupport::TestDatabase.reset!(connection)
      end
    end

    it "raises ValueRecord::Error when INSERT ... RETURNING * yields no rows" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE suppressed_items (
            id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
            label text
          );
          CREATE FUNCTION suppress_insert() RETURNS trigger AS $$
          BEGIN
            RETURN NULL;
          END;
          $$ LANGUAGE plpgsql;
          CREATE TRIGGER suppress_items_insert
            BEFORE INSERT ON suppressed_items
            FOR EACH ROW EXECUTE FUNCTION suppress_insert();
        SQL

        suppressed_class = build_model(table_name: :suppressed_items, adapter:)
        expect { suppressed_class.create!(label: "ignored") }
          .to raise_error(ValueRecord::Error, /Expected INSERT \.\.\. RETURNING \* to return 1 row, got 0/)
      end
    end
  end
end
