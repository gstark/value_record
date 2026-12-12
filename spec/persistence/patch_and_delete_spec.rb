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

RSpec.describe ValueRecord::Persistence, "explicit patches and deletion isolation" do
  it "loads patch update! and delete! without pg, Rails, ActiveRecord, ActiveSupport, or Sequel", :isolation do
    script = <<~'RUBY'
      model = Class.new { extend ValueRecord::Persistence }
      begin
        model.update!(nil, first_name: "Sam")
        abort "Accepted nil key in update!"
      rescue ArgumentError
      end
      begin
        model.delete!(nil)
        abort "Accepted nil key in delete!"
      rescue ArgumentError
      end
      forbidden = %w[pg rails active_record activerecord active_model activemodel active_support activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      leaked = $LOADED_FEATURES.select do |path|
        forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
      end
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
      abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end

RSpec.describe ValueRecord::Persistence, "explicit patches and deletion" do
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

  def capture(adapter, &block)
    adapter.capture_queries(include_schema: true, include_transactions: true, &block)
  end

  describe ".update! by primary key" do
    it "applies keyword and hash patches in one parameterized UPDATE and returns a clean frozen snapshot" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          ALTER TABLE users ADD COLUMN full_name text
            GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED
        SQL
        user_class = build_model(table_name: :users, adapter:)
        original = user_class.find(42)

        keyword_capture = capture(adapter) do
          user_class.update!(42, first_name: "Samuel", bio: nil)
        end

        expect(keyword_capture.events).to contain_exactly(have_attributes(
          category: :update,
          bind_count: 3,
          sql: 'UPDATE "users" SET "first_name" = $1, "bio" = $2 WHERE "users"."id" = $3 RETURNING *'
        ))
        patched = keyword_capture.result
        expect(patched).to be_instance_of(user_class).and be_frozen.and be_persisted
        expect(patched).not_to be_new_record
        expect(patched.changes).to eq({})
        expect(patched).not_to be_changed
        expect(patched.first_name).to eq("Samuel").and be_frozen
        expect(patched.bio).to be_nil
        expect(patched.last_name).to eq("Rivera")
        expect(patched.email).to eq("sam@example.com")
        expect(patched.full_name).to eq("Samuel Rivera").and be_frozen
        expect(original.first_name).to eq("Sam")
        expect(original.bio).to eq("Editor")

        mutable_name = +"Samantha"
        input_hash = {"first_name" => mutable_name}
        hash_capture = capture(adapter) do
          user_class.update!("42", input_hash)
        end

        expect(hash_capture.events).to contain_exactly(have_attributes(
          category: :update,
          bind_count: 2,
          sql: 'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *'
        ))
        expect(hash_capture.result).to have_attributes(
          id: 42,
          first_name: "Samantha",
          bio: nil,
          full_name: "Samantha Rivera"
        )
        expect(hash_capture.result).to be_frozen.and be_persisted
        expect(hash_capture.result.changes).to eq({})
        expect(input_hash).not_to be_frozen
        expect(mutable_name).not_to be_frozen
        mutable_name << "-mutated"
        expect(hash_capture.result.first_name).to eq("Samantha")
      end
    end

    it "works cold without any preliminary SELECT and binds SQL-like values safely" do
      with_test_adapter do |adapter|
        user_class = build_model(table_name: :users, adapter:)
        user_class.schema_cache.fetch(:users)
        payload = "'); DROP TABLE users; -- $1"

        queries = capture(adapter) do
          user_class.update!(42, first_name: payload)
        end

        expect(queries.events).to contain_exactly(have_attributes(
          category: :update,
          bind_count: 2,
          sql: 'UPDATE "users" SET "first_name" = $1 WHERE "users"."id" = $2 RETURNING *'
        ))
        expect(queries.events.first.sql).not_to include("DROP TABLE")
        expect(queries.result).to be_instance_of(user_class).and be_persisted.and be_frozen
        expect(queries.result.first_name).to eq(payload)
        expect(user_class.schema_loaded?).to be(true)
      end
    end

    it "raises RecordNotFound without exposing key or patch values when 0 rows match" do
      with_test_adapter do |adapter|
        user_class = build_model(table_name: :users, adapter:)
        stub_const("User", user_class)
        User.schema_cache.fetch(:users)

        queries = capture(adapter) do
          expect { User.update!(999_999, first_name: "GhostSecret") }
            .to raise_error(ValueRecord::RecordNotFound) { |error|
              expect(error).to have_attributes(model: "User", primary_key: :id, id: nil)
              expect(error.message).to include("User", ":id")
              expect(error.message).not_to match(/999_?999|GhostSecret/)
            }
        end

        expect(queries.events).to contain_exactly(have_attributes(category: :update, affected_rows: 0))
      end
    end

    it "rejects invalid keys, empty patches, mixed arguments, and bad attribute hashes with zero SQL" do
      with_test_adapter do |adapter|
        user_class = build_model(table_name: :users, adapter:)
        stub_const("User", user_class)
        user = User.find(42)
        result = adapter.execute("SELECT first_name FROM users WHERE id = 42")
        projection = ValueRecord::RowMapper.new(mode: :projection).map(result).first
        User.schema_cache.clear!

        queries = capture(adapter) do
          expect { User.update!(42) }.to raise_error(ArgumentError, /empty/i)
          expect { User.update!("42") }.to raise_error(ArgumentError, /empty/i)
          expect { User.update!(42, {}) }.to raise_error(ArgumentError, /empty/i)
          expect { User.update!(nil, first_name: "X") }.to raise_error(ArgumentError, /primary key cannot be nil/i)
          expect { User.update!(user, first_name: "Sam") }.to raise_error(TypeError)
          expect { User.update!(user, {}) }.to raise_error(TypeError)
          expect { User.update!(projection, first_name: "Sam") }.to raise_error(TypeError)
          expect { User.update!({id: 42}, first_name: "Sam") }.to raise_error(TypeError)
          expect { User.update!([42], first_name: "Sam") }.to raise_error(TypeError)
          expect { User.update!(42..43, first_name: "Sam") }.to raise_error(TypeError)
          expect { User.update!(42, {first_name: "A"}, bio: "B") }
            .to raise_error(ArgumentError, /both positional attributes and keyword arguments/)
          expect { User.update!(42, {}, first_name: "A") }
            .to raise_error(ArgumentError, /both positional attributes and keyword arguments/)
          expect { User.update!(42, "not-a-hash") }.to raise_error(ArgumentError, /Expected a Hash/)
          expect { User.update!(42, nil) }.to raise_error(ArgumentError, /Expected a Hash/)
          expect { User.update!(42, {:first_name => "A", "first_name" => "B"}) }
            .to raise_error(ArgumentError, /Duplicate attribute key: :first_name/)
          expect { User.update!(42, {123 => "A"}) }.to raise_error(ArgumentError, /String or Symbol/)
          expect { User.update!(42, {"" => "A"}) }.to raise_error(ArgumentError, /cannot be empty/)
          expect { User.update!(42, {"": "A"}) }.to raise_error(ArgumentError, /cannot be empty/)
        end

        expect(queries.events).to be_empty
      end
    end

    it "rejects unknown columns, primary key overwrites, generated columns, keyless views, and bad scalar types with zero SQL" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          ALTER TABLE users
            ADD COLUMN full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED,
            ADD COLUMN number bigint GENERATED ALWAYS AS IDENTITY
        SQL
        user_class = build_model(table_name: :users, adapter:)
        user_class.schema_cache.fetch(:users)

        queries = capture(adapter) do
          expect { user_class.update!(42, nonexistent: 1) }
            .to raise_error(ArgumentError, /Unknown column :nonexistent/)
          expect { user_class.update!(42, id: 99) }
            .to raise_error(ValueRecord::ImmutablePrimaryKeyError, /primary key :id/)
          expect { user_class.update!(42, "id" => 42) }
            .to raise_error(ValueRecord::ImmutablePrimaryKeyError, /primary key :id/)
          expect { user_class.update!(42, full_name: "Forged") }
            .to raise_error(ArgumentError, /generated.*full_name/)
          expect { user_class.update!(42, number: 999) }
            .to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*number/)
          expect { user_class.update!("not-an-int", first_name: "Sam") }
            .to raise_error(ValueRecord::Types::CastError) { |error| expect(error.field).to eq(:id) }
          expect { user_class.update!(42, company_id: "not-an-int") }
            .to raise_error(ValueRecord::Types::CastError) { |error| expect(error.field).to eq(:company_id) }
          expect { user_class.update!(42, lock_version: 99_999_999_999) }
            .to raise_error(ValueRecord::Types::RangeError) { |error| expect(error.field).to eq(:lock_version) }
        end
        expect(queries.events).to be_empty

        connection.exec("CREATE VIEW user_details AS SELECT id, first_name FROM users")
        view_class = build_model(table_name: :user_details, adapter:)
        view_class.fields :id, :first_name
        view_class.schema_cache.fetch(:user_details)

        view_queries = capture(adapter) do
          expect { view_class.update!(42, first_name: "Sam") }
            .to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(view_queries.events).to be_empty
      end
    end

    it "requires adapter and table_name before execution and prevents unfiltered statements when a custom codec casts to nil" do
      with_test_adapter do |adapter|
        no_adapter = build_model(table_name: :users)
        no_table = build_model(table_name: nil, adapter:)
        nil_casting_codec = Class.new(ValueRecord::Types::IntegerCodec) do
          def cast(value, field: nil)
            return nil if value == "blank"

            super
          end
        end.new(:int8, bits: 64)
        custom_registry = ValueRecord::Types.default_registry.register(
          codec: nil_casting_codec,
          type_name: :int8,
          oid: 20
        )
        guarded_class = build_model(table_name: :users, adapter:, type_registry: custom_registry)
        guarded_class.schema_cache.fetch(:users)

        queries = capture(adapter) do
          expect { no_adapter.update!(42, first_name: "Sam") }
            .to raise_error(ValueRecord::ConfigurationError, /adapter/)
          expect { no_table.update!(42, first_name: "Sam") }
            .to raise_error(ValueRecord::ConfigurationError, /table_name/)
          expect { guarded_class.update!("blank", first_name: "Sam") }
            .to raise_error(ArgumentError, /primary key cannot be nil/i)
        end
        expect(queries.events).to be_empty
      end
    end

    it "propagates constraint violations without exposing bind values" do
      with_test_adapter do |adapter, connection|
        connection.exec("ALTER TABLE users ADD CHECK (length(bio) < 16)")
        user_class = build_model(table_name: :users, adapter:)
        user_class.schema_cache.fetch(:users)

        [
          [ValueRecord::UniqueViolation, "23505", {email: "alex@example.com"}],
          [ValueRecord::NotNullViolation, "23502", {first_name: nil, last_name: "PrivateSurname"}],
          [ValueRecord::ForeignKeyViolation, "23503", {company_id: 999_999}],
          [ValueRecord::CheckViolation, "23514", {bio: "PrivateBiography"}]
        ].each do |violation, state, patch|
          connection.exec("SAVEPOINT before_patch")
          expect { user_class.update!(42, patch) }.to raise_error(violation) { |error|
            expect(error.sqlstate).to eq(state)
            patch.values.compact.each do |value|
              expect(error.full_message).not_to include(value.to_s)
            end
          }
          connection.exec("ROLLBACK TO SAVEPOINT before_patch")
        end

        expect(user_class.update!(42, first_name: "Recovered").first_name).to eq("Recovered")
      end
    end

    it "targets non-id identity primary keys and rejects overwriting them" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE people (
            number bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            name text NOT NULL,
            bio text
          )
        SQL
        person_class = build_model(table_name: :people, adapter:)
        person = person_class.create!(name: "Sam", bio: "Editor")

        queries = capture(adapter) do
          person_class.update!(person.number, name: "Samuel", bio: nil)
        end
        expect(queries.events).to contain_exactly(have_attributes(
          category: :update,
          bind_count: 3,
          sql: 'UPDATE "people" SET "name" = $1, "bio" = $2 WHERE "people"."number" = $3 RETURNING *'
        ))
        expect(queries.result.to_h).to eq(number: person.number, name: "Samuel", bio: nil)

        rejected = capture(adapter) do
          expect { person_class.update!(person.number, number: 999) }
            .to raise_error(ValueRecord::ImmutablePrimaryKeyError, /primary key :number/)
        end
        expect(rejected.events).to be_empty
      end
    end
  end

  describe ".delete!" do
    it "deletes by primary key (integer or string) in one statement and returns a frozen unpersisted snapshot" do
      with_test_adapter do |adapter|
        post_class = build_model(table_name: :posts, adapter:)
        post_class.schema_cache.fetch(:posts)

        by_int = capture(adapter) { post_class.delete!(1) }
        expect(by_int.events).to contain_exactly(have_attributes(
          category: :delete,
          bind_count: 1,
          sql: 'DELETE FROM "posts" WHERE "posts"."id" = $1 RETURNING *'
        ))
        deleted = by_int.result
        expect(deleted).to be_instance_of(post_class).and be_frozen
        expect(deleted).not_to be_persisted
        expect(deleted).to be_new_record
        expect(deleted.changes).to eq({})
        expect(deleted).not_to be_changed
        expect(deleted.id).to eq(1)
        expect(deleted.title).to eq("News").and be_frozen
        expect(deleted.body).to eq("First edition").and be_frozen
        expect(post_class.find_by(id: 1)).to be_nil

        no_write = capture(adapter) do
          expect { post_class.update!(deleted) }.to raise_error(ValueRecord::RecordNotPersistedError)
          expect { post_class.delete!(deleted) }.to raise_error(ValueRecord::RecordNotPersistedError)
        end
        expect(no_write.events).to be_empty

        by_str = capture(adapter) { post_class.delete!("2") }
        expect(by_str.events).to contain_exactly(have_attributes(
          category: :delete,
          bind_count: 1,
          sql: 'DELETE FROM "posts" WHERE "posts"."id" = $1 RETURNING *'
        ))
        expect(by_str.result).to have_attributes(id: 2, title: "Draft", body: nil)
        expect(by_str.result).to be_frozen.and be_new_record
        expect(post_class.find_by(id: 2)).to be_nil
      end
    end

    it "deletes by persisted snapshot using baseline PK, leaves input untouched, and exposes no callbacks or instance delete methods" do
      with_test_adapter do |adapter|
        post_class = build_model(table_name: :posts, adapter:)
        post_class.extend(ValueRecord::Associations::Declarations)
        post_class.belongs_to :user
        user_class = build_model(table_name: :users, adapter:)
        stub_const("User", user_class)

        post = post_class.find(1)
        user = User.find(42)
        loaded = post_class.send(:with_loaded_associations, post, user:)
        edited = loaded.with(title: "Unsaved Local Title")

        queries = capture(adapter) { post_class.delete!(edited) }
        expect(queries.events).to contain_exactly(have_attributes(
          category: :delete,
          bind_count: 1,
          sql: 'DELETE FROM "posts" WHERE "posts"."id" = $1 RETURNING *'
        ))
        deleted = queries.result
        expect(deleted).to be_instance_of(post_class).and be_frozen
        expect(deleted).not_to be_persisted
        expect(deleted.title).to eq("News")
        expect(deleted.loaded_associations).to be_empty
        expect(post_class.find_by(id: 1)).to be_nil

        expect(loaded).to be_frozen.and be_persisted
        expect(loaded.loaded_associations).to eq(user:)
        expect(edited).to be_frozen.and be_persisted
        expect(edited.title).to eq("Unsaved Local Title")
        expect(edited.loaded_associations).to eq(user:)

        %i[delete delete! destroy destroy! update update!].each do |method_name|
          expect(post).not_to respond_to(method_name)
        end
        %i[before_destroy after_destroy around_destroy before_delete after_delete before_update after_update].each do |callback_name|
          expect(post_class).not_to respond_to(callback_name)
        end
      end
    end

    it "propagates ForeignKeyViolation in one DELETE without implicit cascades, callbacks, or leaked values" do
      with_test_adapter do |adapter, connection|
        user_class = build_model(table_name: :users, adapter:)
        post_class = build_model(table_name: :posts, adapter:)
        user42 = user_class.find(42)
        post_count_before = post_class.where(user_id: 42).to_a.size
        expect(post_count_before).to eq(2)

        [42, user42].each do |target|
          connection.exec("SAVEPOINT before_delete")
          queries = capture(adapter) do
            expect { user_class.delete!(target) }.to raise_error(ValueRecord::ForeignKeyViolation) { |error|
              expect(error.sqlstate).to eq("23503")
              expect(error.cause).to be_nil
              expect(error.message).not_to include("42")
              expect(error.full_message).not_to include("sam@example.com")
            }
          end
          expect(queries.events).to contain_exactly(have_attributes(
            category: :delete,
            bind_count: 1,
            sql: 'DELETE FROM "users" WHERE "users"."id" = $1 RETURNING *'
          ))
          connection.exec("ROLLBACK TO SAVEPOINT before_delete")
        end

        sentinel_user = user_class.create!(
          id: 987_654,
          first_name: "Sentinel",
          last_name: "Owner",
          email: "sentinel-fk@example.com"
        )
        post_class.create!(user_id: sentinel_user.id, title: "Child")
        connection.exec("SAVEPOINT before_sentinel_delete")
        expect { user_class.delete!(sentinel_user.id) }.to raise_error(ValueRecord::ForeignKeyViolation) { |error|
          expect(error.sqlstate).to eq("23503")
          expect(error.cause).to be_nil
          expect(error.full_message).not_to include("987654")
          expect(error.full_message).not_to include("sentinel-fk@example.com")
        }
        connection.exec("ROLLBACK TO SAVEPOINT before_sentinel_delete")

        expect(user42).to be_frozen.and be_persisted
        expect(user_class.find(42).first_name).to eq("Sam")
        expect(post_class.where(user_id: 42).to_a.size).to eq(post_count_before)
      end
    end

    it "raises RecordNotFound without exposing key values when 0 rows match or a snapshot was already deleted" do
      with_test_adapter do |adapter|
        post_class = build_model(table_name: :posts, adapter:)
        stub_const("Post", post_class)
        post = Post.find(1)
        Post.delete!(post)

        [999_999, post].each do |target|
          queries = capture(adapter) do
            expect { Post.delete!(target) }.to raise_error(ValueRecord::RecordNotFound) { |error|
              expect(error).to have_attributes(model: "Post", primary_key: :id, id: nil)
              expect(error.message).to include("Post", ":id")
              expect(error.message).not_to match(/999_?999|News/)
            }
          end
          expect(queries.events).to contain_exactly(have_attributes(category: :delete, affected_rows: 0))
        end
      end
    end

    it "rejects nil, non-scalars, wrong classes, unsaved records, bad types, keyless views, and missing config with zero SQL" do
      with_test_adapter do |adapter, connection|
        user_class = build_model(table_name: :users, adapter:)
        stub_const("User", user_class)
        result = adapter.execute("SELECT first_name FROM users WHERE id = 42")
        projection = ValueRecord::RowMapper.new(mode: :projection).map(result).first
        sibling = Class.new(ValueRecord::Record) { fields :id }.new(id: 42)
        subclass = Class.new(User) { fields :id }.new(id: 42)
        unsaved = Class.new(User) { fields :id }
        User.fields :id, :first_name
        unsaved_user = User.new(id: 42, first_name: "Sam")
        User.schema_cache.clear!

        pre_schema_queries = capture(adapter) do
          expect { User.delete!(nil) }.to raise_error(ArgumentError, /primary key cannot be nil/i)
          expect { User.delete!([]) }.to raise_error(TypeError)
          expect { User.delete!({}) }.to raise_error(TypeError)
          expect { User.delete!(1..2) }.to raise_error(TypeError)
          expect { User.delete!(projection) }.to raise_error(TypeError, /expected User, got/)
          expect { User.delete!(sibling) }.to raise_error(TypeError, /expected User, got/)
          expect { User.delete!(subclass) }.to raise_error(TypeError, /expected User, got/)
          expect { User.delete!(unsaved.new(id: 42)) }.to raise_error(TypeError, /expected User, got/)
          expect { User.delete!(unsaved_user) }.to raise_error(ValueRecord::RecordNotPersistedError)
        end
        expect(pre_schema_queries.events).to be_empty

        User.schema_cache.fetch(:users)
        missing_pk_snapshot = User.send(:from_read_row, {id: nil, first_name: "Sam"})
        nil_casting_codec = Class.new(ValueRecord::Types::IntegerCodec) do
          def cast(value, field: nil)
            return nil if value == "blank"

            super
          end
        end.new(:int8, bits: 64)
        custom_registry = ValueRecord::Types.default_registry.register(
          codec: nil_casting_codec,
          type_name: :int8,
          oid: 20
        )
        guarded_class = build_model(table_name: :users, adapter:, type_registry: custom_registry)
        guarded_class.schema_cache.fetch(:users)
        no_adapter = build_model(table_name: :users)
        no_table = build_model(table_name: nil, adapter:)

        schema_warm_queries = capture(adapter) do
          expect { User.delete!("not-an-int") }
            .to raise_error(ValueRecord::Types::CastError) { |error| expect(error.field).to eq(:id) }
          expect { User.delete!(99_999_999_999_999_999_999) }
            .to raise_error(ValueRecord::Types::RangeError) { |error| expect(error.field).to eq(:id) }
          expect { User.delete!(missing_pk_snapshot) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { guarded_class.delete!("blank") }.to raise_error(ArgumentError, /primary key cannot be nil/i)
          expect { no_adapter.delete!(42) }.to raise_error(ValueRecord::ConfigurationError, /adapter/)
          expect { no_table.delete!(42) }.to raise_error(ValueRecord::ConfigurationError, /table_name/)
        end
        expect(schema_warm_queries.events).to be_empty

        connection.exec("CREATE VIEW user_details AS SELECT id, first_name FROM users")
        view_class = build_model(table_name: :user_details, adapter:)
        view_class.fields :id, :first_name
        view_record = view_class.order(:id).first!

        view_queries = capture(adapter) do
          expect { view_class.delete!(42) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { view_class.delete!(view_record) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(view_queries.events).to be_empty

        connection.exec("CREATE VIEW user_names AS SELECT first_name FROM users")
        keyless_class = build_model(table_name: :user_names, adapter:)
        keyless_record = keyless_class.order(:first_name).first!
        keyless_class.schema_cache.clear!

        cold_view_queries = capture(adapter) do
          expect { keyless_class.delete!(keyless_record) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          expect { keyless_class.delete!(42) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(cold_view_queries.events).to be_empty
      end
    end

    it "deletes rows from tables with non-id identity keys and UUID keys" do
      with_test_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE people (
            number bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            name text NOT NULL
          );
          CREATE TABLE uuid_documents (
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            title text NOT NULL
          );
        SQL
        person_class = build_model(table_name: :people, adapter:)
        person = person_class.create!(name: "Sam")
        doc_class = build_model(table_name: :uuid_documents, adapter:)
        doc = doc_class.create!(title: "Spec")

        person_queries = capture(adapter) { person_class.delete!(person.number) }
        expect(person_queries.events).to contain_exactly(have_attributes(
          category: :delete,
          bind_count: 1,
          sql: 'DELETE FROM "people" WHERE "people"."number" = $1 RETURNING *'
        ))
        expect(person_queries.result).to have_attributes(number: person.number, name: "Sam")
        expect(person_queries.result).to be_frozen.and be_new_record

        doc_queries = capture(adapter) { doc_class.delete!(doc.id.upcase) }
        expect(doc_queries.events).to contain_exactly(have_attributes(
          category: :delete,
          bind_count: 1,
          sql: 'DELETE FROM "uuid_documents" WHERE "uuid_documents"."id" = $1 RETURNING *'
        ))
        expect(doc_queries.result).to have_attributes(id: doc.id, title: "Spec")
        expect(doc_queries.result).to be_frozen.and be_new_record
      end
    end
  end
end
