# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "ValueRecord complete lifecycle" do
  before(:context) do
    TestSupport::TestDatabase.setup!
  end

  after(:context) do
    TestSupport::TestDatabase.reset!
  end

  def with_lifecycle_adapter
    TestSupport::TestDatabase.reset!
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter, connection
    end
  end

  def build_user_model(adapter:, locking: false)
    user_class = Class.new(ValueRecord::Record) do
      table_name :users
      optimistic_locking true if locking
      scope :active, -> { where(active: true) }

      def full_name
        "#{first_name} #{last_name}"
      end
    end
    user_class.adapter = adapter
    user_class
  end

  describe "out-of-the-box Record wiring and shared Schema::Cache" do
    it "shares a single Schema::Cache across Querying reads and Persistence writes without manual extend" do
      with_lifecycle_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          INSERT INTO users (first_name, last_name, email)
          VALUES ('Sam', 'Rivera', 'sam@example.com')
        SQL

        user_class = build_user_model(adapter:)
        stub_const("LifecycleUser", user_class)

        find_capture = adapter.capture_queries(include_schema: true) do
          LifecycleUser.find_by!(email: "sam@example.com")
        end
        expect(find_capture.schema_events.size).to eq(1)
        expect(find_capture.application_events.size).to eq(1)

        loaded = find_capture.result
        update_capture = adapter.capture_queries(include_schema: true) do
          LifecycleUser.update!(loaded.with(first_name: "Samuel"))
        end
        expect(update_capture.schema_events).to be_empty
        expect(update_capture.application_events.size).to eq(1)
        expect(update_capture.result.first_name).to eq("Samuel")

        delete_capture = adapter.capture_queries(include_schema: true) do
          LifecycleUser.delete!(update_capture.result)
        end
        expect(delete_capture.schema_events).to be_empty
        expect(delete_capture.application_events.size).to eq(1)
      end
    end

    it "shares one Schema::Cache across create!, find, scope, update!, and delete! with exact query counts" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:, locking: true)
        stub_const("ScopedUser", user_class)

        create_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          ScopedUser.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")
        end
        created = create_capture.result
        expect(create_capture.schema_events.size).to eq(1)
        expect(create_capture.application_events.size).to eq(1)
        expect(create_capture.transaction_events).to be_empty

        read_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          found = ScopedUser.find(created.id)
          scoped = ScopedUser.active.where.not(email: nil).order(:id).to_a
          [found, scoped]
        end
        found, scoped = read_capture.result
        expect(found).to eq(created)
        expect(scoped).to eq([created])
        expect(read_capture.schema_events).to be_empty
        expect(read_capture.application_events.size).to eq(2)
        expect(read_capture.transaction_events).to be_empty

        update_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          ScopedUser.update!(found.with(first_name: "Samuel"))
        end
        expect(update_capture.schema_events).to be_empty
        expect(update_capture.application_events.size).to eq(1)
        expect(update_capture.transaction_events).to be_empty

        delete_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          ScopedUser.delete!(update_capture.result)
        end
        expect(delete_capture.schema_events).to be_empty
        expect(delete_capture.application_events.size).to eq(1)
        expect(delete_capture.transaction_events).to be_empty
      end
    end

    it "switches and clears schema_cache cleanly when adapter changes on a model or subclass" do
      with_lifecycle_adapter do |adapter1|
        TestSupport::TestDatabase.with_connection do |other_connection|
          adapter2 = ValueRecord::Adapter.from_connection(other_connection)

          base_class = Class.new(ValueRecord::Record)
          base_class.adapter = adapter1

          child_class = Class.new(base_class) do
            table_name :users
          end

          expect(child_class.schema_cache).to equal(base_class.schema_cache)

          child_class.adapter = adapter2
          expect(child_class.schema_cache).not_to equal(base_class.schema_cache)

          sibling_class = Class.new(ValueRecord::Record)
          sibling_class.adapter = adapter2
          expect(child_class.schema_cache).to equal(sibling_class.schema_cache)

          child_class.adapter = nil
          expect(child_class.adapter).to be_nil
          expect(child_class.schema_cache).to be_nil

          # Explicit schema_cache on a parent must not leak into a subclass that sets its own adapter.
          custom_cache = ValueRecord::Schema::Cache.for_adapter(adapter1)
          base_class.schema_cache = custom_cache

          inheriting_child = Class.new(base_class)
          expect(inheriting_child.schema_cache).to equal(custom_cache)

          overridden_child = Class.new(base_class)
          overridden_child.adapter = adapter2
          expect(overridden_child.schema_cache).to equal(sibling_class.schema_cache)
          expect(overridden_child.schema_cache).not_to equal(custom_cache)

          detached_child = Class.new(base_class)
          detached_child.adapter = nil
          expect(detached_child.schema_cache).to be_nil
        end
      end
    end

    it "wires Querying, Scoping, Persistence, and Associations::Declarations in the expected precedence order" do
      with_lifecycle_adapter do |adapter|
        company_class = Class.new(ValueRecord::Record)
        stub_const("Company", company_class)

        user_class = Class.new(ValueRecord::Record) do
          belongs_to :company
          scope :active, -> { where(active: true) }
        end
        stub_const("WiredUser", user_class)
        WiredUser.adapter = adapter

        expect(WiredUser.all).to respond_to(:active)
        expect(WiredUser.reflect_on_association(:company).target_class).to equal(Company)
        expect(WiredUser.method(:all).owner).to eq(ValueRecord::Scoping)
        expect(WiredUser.method(:schema_cache).owner).to eq(ValueRecord::ModelConfiguration)
      end
    end
  end

  describe "timestamp ownership and server-generated values" do
    it "uses database defaults when omitted, preserves caller timestamps, and never silently mutates updated_at" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:)

        defaulted = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")
        expect(defaulted.id).to be_a(Integer).and be > 0
        expect(defaulted.active).to be(true)
        expect(defaulted.lock_version).to eq(0)
        expect(defaulted.created_at).to be_a(Time).and be_utc
        expect(defaulted.updated_at).to be_a(Time).and be_utc

        explicit_created = Time.utc(2025, 6, 15, 8, 30, 0)
        explicit_updated = Time.utc(2025, 6, 15, 9, 45, 0)
        caller_owned = user_class.create!(
          first_name: "Ada",
          last_name: "Lovelace",
          email: "ada@example.com",
          created_at: explicit_created,
          updated_at: explicit_updated
        )
        expect(caller_owned.created_at).to eq(explicit_created)
        expect(caller_owned.updated_at).to eq(explicit_updated)

        update_capture = adapter.capture_queries do
          user_class.update!(caller_owned.with(bio: "Mathematician"))
        end
        updated = update_capture.result
        expect(update_capture.application_events.size).to eq(1)
        expect(update_capture.application_events.first.sql).not_to include("updated_at")
        expect(updated.created_at).to eq(explicit_created)
        expect(updated.updated_at).to eq(explicit_updated)

        next_updated = Time.utc(2025, 6, 16, 12, 0, 0)
        explicitly_touched = user_class.update!(updated.with(updated_at: next_updated))
        expect(explicitly_touched.updated_at).to eq(next_updated)
      end
    end

    it "reflects GENERATED ALWAYS identity PK and STORED generated columns via RETURNING * on create! and update!" do
      with_lifecycle_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE lifecycle_generated_profiles (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            first_name text NOT NULL,
            last_name text NOT NULL,
            display_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED,
            created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
          )
        SQL

        begin
          profile_class = Class.new(ValueRecord::Record) do
            table_name :lifecycle_generated_profiles
          end
          profile_class.adapter = adapter

          created = profile_class.create!(first_name: "Grace", last_name: "Hopper")
          expect(created).to be_persisted.and be_frozen
          expect(created.id).to eq(1)
          expect(created.display_name).to eq("Grace Hopper").and be_frozen
          expect(created.created_at).to be_a(Time).and be_utc
          expect(created.changes).to eq({})

          updated = profile_class.update!(created.with(first_name: "Admiral Grace"))
          expect(updated.id).to eq(1)
          expect(updated.display_name).to eq("Admiral Grace Hopper").and be_frozen
          expect(updated.changes).to eq({})
        ensure
          connection.exec("DROP TABLE IF EXISTS lifecycle_generated_profiles")
        end
      end
    end
  end

  describe "immutable edits, partial updates, reversion, and failed writes" do
    it "tracks chained edits against baseline, emits a partial UPDATE, skips SQL on reversion, and retains changes on failure" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:, locking: true)

        sam = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")
        user_class.create!(first_name: "Ada", last_name: "Lovelace", email: "ada@example.com")

        loaded = user_class.find(sam.id)

        edit_capture = adapter.capture_queries(include_schema: true) do
          loaded.with(first_name: "Samuel").with(bio: "Author")
        end
        renamed = edit_capture.result
        expect(edit_capture.count).to eq(0)
        expect(loaded.first_name).to eq("Sam")
        expect(loaded.bio).to be_nil
        expect(loaded.changes).to eq({})
        expect(renamed).to be_frozen
        expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"], bio: [nil, "Author"]})

        update_capture = adapter.capture_queries(include_schema: true) do
          user_class.update!(renamed)
        end
        saved = update_capture.result
        expect(update_capture.schema_events).to be_empty
        expect(update_capture.application_events.size).to eq(1)
        expect(update_capture.application_events.first.sql).to include('"first_name"', '"bio"', '"lock_version"')
        expect(update_capture.application_events.first.sql).not_to include('"last_name"', '"email"', '"active"')
        expect(saved).to be_persisted.and be_frozen
        expect(saved.first_name).to eq("Samuel")
        expect(saved.bio).to eq("Author")
        expect(saved.lock_version).to eq(1)
        expect(saved.changes).to eq({})
        expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"], bio: [nil, "Author"]})

        reverted = saved.with(first_name: "Temp").with(bio: "Draft").with(first_name: "Samuel").with(bio: "Author")
        expect(reverted.changes).to eq({})
        expect(reverted.changed?).to be(false)

        revert_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          user_class.update!(reverted)
        end
        expect(revert_capture.count).to eq(0)
        expect(revert_capture.result).to eq(saved).and be_frozen
        expect(revert_capture.result.changes).to eq({})

        # Unique violation leaves DB untouched and retains proposed changes on the caller's value.
        duplicate_email = saved.with(email: "ada@example.com")
        unique_capture = adapter.capture_queries(include_schema: true) do
          expect { user_class.update!(duplicate_email) }.to raise_error(ValueRecord::UniqueViolation)
        end
        expect(unique_capture.application_events.size).to eq(1)
        expect(duplicate_email.changes).to eq({email: ["sam@example.com", "ada@example.com"]})
        expect(user_class.find(sam.id).email).to eq("sam@example.com")

        # Stale-version conflict leaves DB untouched and retains proposed changes on the caller's value.
        stale_edit = loaded.with(bio: "Stale")
        stale_capture = adapter.capture_queries(include_schema: true) do
          expect { user_class.update!(stale_edit) }.to raise_error(ValueRecord::StaleRecordError)
        end
        expect(stale_capture.application_events.size).to eq(2)
        expect(stale_edit.changes).to eq({bio: [nil, "Stale"]})
        expect(user_class.find(sam.id).bio).to eq("Author")
        expect(user_class.find(sam.id).lock_version).to eq(1)
      end
    end
  end

  describe "transaction and savepoint rollback on database errors" do
    it "rolls back earlier writes on a database error and keeps the connection usable" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:, locking: true)

        sam = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")
        user_class.create!(first_name: "Ada", last_name: "Lovelace", email: "ada@example.com")

        tx_capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          expect {
            adapter.transaction do
              user_class.update!(sam.with(bio: "Should roll back"))
              user_class.create!(first_name: "Dup", last_name: "User", email: "ada@example.com")
            end
          }.to raise_error(ValueRecord::UniqueViolation)
        end

        expect(tx_capture.schema_events).to be_empty
        expect(tx_capture.application_events.size).to eq(2)
        expect(tx_capture.transaction_events.map(&:sql)).to eq(["BEGIN", "ROLLBACK"])

        reloaded = user_class.find(sam.id)
        expect(reloaded.bio).to be_nil
        expect(reloaded.lock_version).to eq(0)
        expect(user_class.order(:id).to_a.map(&:email)).to eq(["sam@example.com", "ada@example.com"])
      end
    end

    it "rolls back only a failing savepoint while preserving outer transaction writes" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:, locking: true)

        sam = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")

        adapter.transaction do
          user_class.update!(sam.with(bio: "Committed outer write"))

          expect {
            adapter.transaction(requires_new: true) do
              user_class.create!(first_name: "Inner", last_name: "Write", email: "inner@example.com")
              user_class.create!(first_name: "Broken", last_name: "Write", email: "sam@example.com")
            end
          }.to raise_error(ValueRecord::UniqueViolation)
        end

        reloaded = user_class.find(sam.id)
        expect(reloaded.bio).to eq("Committed outer write")
        expect(reloaded.lock_version).to eq(1)
        expect(user_class.find_by(email: "inner@example.com")).to be_nil
      end
    end
  end

  describe "key patch, deletion, and instance surface" do
    it "patches by key, deletes returning a deeply frozen unpersisted snapshot, and raises RecordNotFound afterwards" do
      with_lifecycle_adapter do |adapter|
        user_class = build_user_model(adapter:, locking: true)
        created = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")

        patched = user_class.update!(created.id, bio: "Final")
        expect(patched).to be_persisted.and be_frozen
        expect(patched.bio).to eq("Final")
        expect(patched.lock_version).to eq(1)

        deleted = user_class.delete!(patched)
        expect(deleted).to be_frozen
        expect(deleted.persisted?).to be(false)
        expect(deleted.new_record?).to be(true)
        expect(deleted.id).to eq(created.id)
        expect(deleted.bio).to eq("Final").and be_frozen
        expect(deleted.to_h).to be_frozen
        expect(deleted.changes).to eq({}).and be_frozen

        expect { user_class.find(deleted.id) }.to raise_error(ValueRecord::RecordNotFound)
      end
    end

    it "keeps persistence, validation, callback, and query methods off instances even on fully featured models" do
      with_lifecycle_adapter do |adapter|
        company_class = Class.new(ValueRecord::Record)
        stub_const("SurfaceCompany", company_class)

        user_class = Class.new(ValueRecord::Record) do
          table_name :users
          optimistic_locking true
          belongs_to :company, class_name: "SurfaceCompany"
          scope :active_users, -> { where(active: true) }
        end
        user_class.adapter = adapter

        user = user_class.create!(first_name: "Sam", last_name: "Rivera", email: "sam@example.com")
        forbidden = %i[
          save save! update update! delete delete! destroy destroy! reload
          valid? invalid? validate errors
          before_save after_save
          where order limit find find_by first first! all count exists? active_users company
        ]

        forbidden.each do |method_name|
          expect(user).not_to respond_to(method_name)
        end

        expect(ValueRecord::Record.public_instance_methods(false)).to contain_exactly(
          :==, :eql?, :hash, :inspect, :to_s,
          :members, :to_h, :deconstruct, :deconstruct_keys,
          :persisted?, :new_record?, :respond_to?,
          :association, :association_loaded?, :loaded_associations,
          :with, :changes, :changed?
        )
      end
    end
  end

  describe "runnable lifecycle example script" do
    it "runs doc/examples/lifecycle.rb cleanly against PostgreSQL with exact statement counts and zero Rails loaded" do
      script_path = File.expand_path("../doc/examples/lifecycle.rb", __dir__)
      env = {}
      env["VALUE_RECORD_TEST_DB"] = ENV["VALUE_RECORD_TEST_DB"] if ENV["VALUE_RECORD_TEST_DB"]
      env["VALUE_RECORD_TEST_DATABASE_URL"] = ENV["VALUE_RECORD_TEST_DATABASE_URL"] if ENV["VALUE_RECORD_TEST_DATABASE_URL"]

      stdout, stderr, status = Open3.capture3(
        env,
        RbConfig.ruby, "-Ilib", "-Ispec", script_path
      )

      expect(status).to be_success, "stdout:\n#{stdout}\nstderr:\n#{stderr}"
      expect(stderr).to be_empty
      expect(stdout).to include("Create with DB defaults")
      expect(stdout).to include("Reversion update! (no-op)")
      expect(stdout).to include("Transaction rollback on error")
      expect(stdout).to include("Totals (app: 14, schema: 1, tx: 2, total: 17)")
      expect(stdout).to include("Lifecycle verified: OK")
    end
  end

  describe "dependency isolation", :isolation do
    it "loads value_record and defines a full model subclass without loading pg, Rails, or Sequel or opening connections" do
      script = <<~'RUBY'
        require "value_record"

        class Company < ValueRecord::Record
        end

        class User < ValueRecord::Record
          optimistic_locking true
          belongs_to :company
          scope :active, -> { where(active: true) }

          def full_name
            "#{first_name} #{last_name}"
          end
        end

        abort "Missing scope :active" unless User.scopes.key?(:active)
        abort "Missing association :company" unless User.reflect_on_association(:company)&.target_class == Company
        abort "Expected optimistic locking" unless User.optimistic_locking? && User.locking_column == :lock_version
        abort "Found PG constant" if defined?(PG)
        abort "Loaded pg.rb" if $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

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
