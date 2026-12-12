# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"
require "value_record/record"

RSpec.describe ValueRecord::Persistence, "upserts" do
  it "loads the upsert API without pg, Rails, ActiveRecord, ActiveSupport or Sequel", :isolation do
    script = <<~'RUBY'
      model = Class.new { extend ValueRecord::Persistence }
      abort "Missing upsert API" unless model.upsert_all([], unique_by: :email).empty?
      forbidden = %w[pg rails activerecord activemodel activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  def with_users
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield build_model(adapter, :users), adapter, connection
    end
  end

  def build_model(adapter, table)
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence

      self.table_name = table
      self.adapter = adapter
    end
  end

  def user(email, first_name: "Ada", last_name: "Lee")
    {first_name:, last_name:, email:}
  end

  it "returns an immutable empty result without loading the schema or starting a transaction" do
    with_users do |users, adapter|
      capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
        users.upsert_all([], unique_by: :users_email_key)
      end

      expect(capture.events).to be_empty
      result = capture.result
      expect(result).to be_a(ValueRecord::BulkInsertResult).and be_frozen
      expect(result.inserted_count).to eq(0)
      expect(result.count).to eq(0)
      expect(result).to be_empty
      expect(result.rows).to eq([]).and be_frozen
    end
  end

  it "inserts on first run and updates writable columns, increments lock_version, and preserves created_at and untouched columns on rerun" do
    with_users do |users, adapter, connection|
      existing = users.create!(
        first_name: "Old",
        last_name: "Name",
        email: "ada@example.com",
        bio: "Keep this bio",
        active: false,
        created_at: Time.utc(2024, 1, 2, 3, 4, 5),
        updated_at: Time.utc(2024, 1, 2, 3, 4, 5)
      )

      rows = [
        user("ada@example.com", first_name: "Ada", last_name: "Lovelace"),
        user("grace@example.com", first_name: "Grace", last_name: "Hopper")
      ]

      first_capture = adapter.capture_queries do
        users.upsert_all(rows, unique_by: :users_email_key, returning: :*)
      end

      expect(first_capture.events.size).to eq(1)
      expect(first_capture.events.first.category).to eq(:insert)
      expect(first_capture.events.first.sql).to eq(
        'INSERT INTO "users" ("first_name", "last_name", "email") VALUES ($1, $2, $3), ($4, $5, $6) ' \
        'ON CONFLICT ON CONSTRAINT "users_email_key" DO UPDATE SET ' \
        '"first_name" = EXCLUDED."first_name", "last_name" = EXCLUDED."last_name", ' \
        '"lock_version" = "users"."lock_version" + 1 RETURNING *'
      )

      first_result = first_capture.result
      expect(first_result.count).to eq(2)
      ada, grace = first_result.rows

      expect(ada).to be_an_instance_of(users).and be_persisted.and be_frozen
      expect(ada.id).to eq(existing.id)
      expect(ada.first_name).to eq("Ada")
      expect(ada.last_name).to eq("Lovelace")
      expect(ada.bio).to eq("Keep this bio")
      expect(ada.active).to be(false)
      expect(ada.lock_version).to eq(1)
      expect(ada.created_at).to eq(existing.created_at)
      expect(ada.updated_at).to eq(existing.updated_at)

      expect(grace.first_name).to eq("Grace")
      expect(grace.last_name).to eq("Hopper")
      expect(grace.lock_version).to eq(0)
      expect(grace.active).to be(true)
      expect(grace.bio).to be_nil

      # Re-running the exact same batch updates both rows cleanly and increments lock_version again.
      rerun_result = users.upsert_all(rows, unique_by: :users_email_key, returning: :*)
      ada_rerun, grace_rerun = rerun_result.rows

      expect(rerun_result.count).to eq(2)
      expect(ada_rerun.id).to eq(ada.id)
      expect(ada_rerun.lock_version).to eq(2)
      expect(ada_rerun.created_at).to eq(existing.created_at)
      expect(ada_rerun.bio).to eq("Keep this bio")
      expect(ada_rerun.active).to be(false)

      expect(grace_rerun.id).to eq(grace.id)
      expect(grace_rerun.lock_version).to eq(1)
      expect(grace_rerun.created_at).to eq(grace.created_at)
      expect(connection.exec("SELECT count(*) FROM users").getvalue(0, 0).to_i).to eq(2)
    end
  end

  it "supports single-column, composite-column (order-independent), primary key, and standalone unique index conflict targets" do
    with_users do |users, adapter, connection|
      # Single column name (Symbol and String)
      col_capture = adapter.capture_queries do
        users.upsert_all([user("col@example.com", first_name: "First")], unique_by: :email, returning: [:id, :first_name])
      end
      expect(col_capture.events.first.sql).to include('ON CONFLICT ("email") DO UPDATE SET')
      expect(col_capture.result.rows).to eq([{id: 1, first_name: "First"}])

      updated_col = users.upsert_all(
        [user("col@example.com", first_name: "Second")],
        unique_by: "email",
        returning: [:id, :first_name, :lock_version]
      )
      expect(updated_col.rows).to eq([{id: 1, first_name: "Second", lock_version: 1}])

      # Named primary key constraint with GENERATED BY DEFAULT AS IDENTITY
      pk_capture = adapter.capture_queries do
        users.upsert_all(
          [{id: 1, first_name: "Primary", last_name: "Key", email: "pk@example.com"}],
          unique_by: :users_pkey,
          returning: [:id, :first_name, :email, :lock_version]
        )
      end
      expect(pk_capture.events.first.sql).to include('ON CONFLICT ON CONSTRAINT "users_pkey" DO UPDATE SET')
      expect(pk_capture.result.rows).to eq([{id: 1, first_name: "Primary", email: "pk@example.com", lock_version: 2}])

      # Composite unique constraint & standalone CREATE UNIQUE INDEX (no pg_constraint row)
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE memberships (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            tenant_id integer NOT NULL,
            code text NOT NULL,
            external_ref text NOT NULL,
            label text NOT NULL,
            CONSTRAINT memberships_tenant_code_key UNIQUE (tenant_id, code)
          );
          CREATE UNIQUE INDEX idx_memberships_external_ref ON memberships (external_ref);
          CREATE UNIQUE INDEX idx_memberships_composite_idx ON memberships (tenant_id, external_ref) INCLUDE (label);
        SQL
        memberships = build_model(adapter, :memberships)

        # Composite column list in reversed order matches UNIQUE (tenant_id, code)
        first_comp = adapter.capture_queries do
          memberships.upsert_all(
            [{tenant_id: 10, code: "alpha", external_ref: "ext-1", label: "v1"}],
            unique_by: ["code", :tenant_id],
            returning: [:id, :label]
          )
        end
        expect(first_comp.events.first.sql).to include('ON CONFLICT ("tenant_id", "code") DO UPDATE SET')
        expect(first_comp.result.rows).to eq([{id: 1, label: "v1"}])

        second_comp = memberships.upsert_all(
          [{tenant_id: 10, code: "alpha", external_ref: "ext-1", label: "v2"}],
          unique_by: [:tenant_id, :code],
          returning: [:id, :label]
        )
        expect(second_comp.rows).to eq([{id: 1, label: "v2"}])

        # Standalone CREATE UNIQUE INDEX referenced by index name emits column list, not ON CONSTRAINT
        standalone_capture = adapter.capture_queries do
          memberships.upsert_all(
            [{tenant_id: 10, code: "alpha", external_ref: "ext-1", label: "v3"}],
            unique_by: :idx_memberships_external_ref,
            returning: [:id, :label]
          )
        end
        expect(standalone_capture.events.first.sql).to include('ON CONFLICT ("external_ref") DO UPDATE SET')
        expect(standalone_capture.events.first.sql).not_to include("ON CONSTRAINT")
        expect(standalone_capture.result.rows).to eq([{id: 1, label: "v3"}])

        # Unique index with INCLUDE column matches key columns only
        include_capture = adapter.capture_queries do
          memberships.upsert_all(
            [{tenant_id: 10, code: "alpha", external_ref: "ext-1", label: "v4"}],
            unique_by: [:tenant_id, :external_ref],
            returning: [:id, :label]
          )
        end
        expect(include_capture.events.first.sql).to include('ON CONFLICT ("tenant_id", "external_ref") DO UPDATE SET')
        expect(include_capture.result.rows).to eq([{id: 1, label: "v4"}])

        raise ValueRecord::Rollback
      end
    end
  end

  it "caches unique-index catalog metadata per TableMetadata identity and refreshes after schema_cache.reload" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE catalog_items (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            code text NOT NULL UNIQUE,
            alt_code text NOT NULL,
            name text NOT NULL
          )
        SQL
        items = build_model(adapter, :catalog_items)
        items.schema_cache.fetch(:catalog_items)

        first = adapter.capture_queries(include_schema: true) do
          items.upsert_all([{code: "c1", alt_code: "a1", name: "One"}], unique_by: :code)
        end
        second = adapter.capture_queries(include_schema: true) do
          items.upsert_all([{code: "c1", alt_code: "a1", name: "Two"}], unique_by: :code)
        end

        expect(first.schema_events.size).to eq(1)
        expect(second.schema_events).to be_empty

        # Adding a new unique index without altering columns still refreshes after reload.
        connection.exec("CREATE UNIQUE INDEX idx_catalog_items_alt_code ON catalog_items (alt_code)")
        items.schema_cache.reload(:catalog_items)

        reloaded = adapter.capture_queries(include_schema: true) do
          items.upsert_all([{code: "c1", alt_code: "a1", name: "Three"}], unique_by: :idx_catalog_items_alt_code, returning: :name)
        end
        expect(reloaded.schema_events.size).to eq(1)
        expect(reloaded.result.rows).to eq([{name: "Three"}])

        warm_again = adapter.capture_queries(include_schema: true) do
          items.upsert_all([{code: "c1", alt_code: "a1", name: "Four"}], unique_by: :idx_catalog_items_alt_code, returning: :name)
        end
        expect(warm_again.schema_events).to be_empty
        expect(warm_again.result.rows).to eq([{name: "Four"}])

        raise ValueRecord::Rollback
      end
    end
  end

  it "updates only update_only columns on conflict while using all supplied columns on fresh inserts" do
    with_users do |users, adapter|
      t1 = Time.utc(2024, 5, 1, 10, 0, 0)
      t2 = Time.utc(2025, 6, 2, 12, 30, 0)
      t3 = Time.utc(2026, 7, 3, 14, 45, 0)

      existing = users.create!(
        first_name: "Original",
        last_name: "Keeper",
        email: "existing@example.com",
        bio: "Original bio",
        created_at: t1,
        updated_at: t1
      )

      rows = [
        {
          first_name: "Updated",
          last_name: "IgnoredOnConflict",
          email: "existing@example.com",
          bio: "Ignored bio",
          created_at: t2,
          updated_at: t2
        },
        {
          first_name: "Fresh",
          last_name: "Insert",
          email: "fresh@example.com",
          bio: "Fresh bio",
          created_at: t2,
          updated_at: t2
        }
      ]

      capture = adapter.capture_queries do
        users.upsert_all(rows, unique_by: :email, update_only: [:first_name, "updated_at"], returning: :*)
      end

      expect(capture.events.first.sql).to include(
        'DO UPDATE SET "first_name" = EXCLUDED."first_name", "updated_at" = EXCLUDED."updated_at", ' \
        '"lock_version" = "users"."lock_version" + 1 RETURNING *'
      )

      updated, fresh = capture.result.rows
      expect(updated.id).to eq(existing.id)
      expect(updated.first_name).to eq("Updated")
      expect(updated.last_name).to eq("Keeper")
      expect(updated.bio).to eq("Original bio")
      expect(updated.created_at).to eq(t1)
      expect(updated.updated_at).to eq(t2)
      expect(updated.lock_version).to eq(1)

      expect(fresh.first_name).to eq("Fresh")
      expect(fresh.last_name).to eq("Insert")
      expect(fresh.bio).to eq("Fresh bio")
      expect(fresh.created_at).to eq(t2)
      expect(fresh.updated_at).to eq(t2)
      expect(fresh.lock_version).to eq(0)

      # Single-symbol update_only leaves updated_at untouched even when supplied in rows.
      only_bio = users.upsert_all(
        [{first_name: "Ignored", last_name: "Ignored", email: "existing@example.com", bio: "New bio", updated_at: t3}],
        unique_by: :email,
        update_only: :bio,
        returning: :*
      ).rows.first

      expect(only_bio.first_name).to eq("Updated")
      expect(only_bio.bio).to eq("New bio")
      expect(only_bio.updated_at).to eq(t2)
      expect(only_bio.lock_version).to eq(2)
    end
  end

  it "applies explicit timestamp policy on tables without lock_version and recomputes stored generated columns" do
    with_users do |_, adapter, connection|
      companies = build_model(adapter, :companies)
      t1 = Time.utc(2024, 1, 1, 0, 0, 0)
      t2 = Time.utc(2025, 2, 2, 0, 0, 0)

      inserted = companies.upsert_all(
        [{name: "Acme", slug: "acme", industry: "Tools", created_at: t1, updated_at: t1}],
        unique_by: :companies_slug_key,
        returning: :*
      ).rows.first
      expect(inserted.created_at).to eq(t1)
      expect(inserted.updated_at).to eq(t1)

      # Default update preserves created_at, updates supplied updated_at, and leaves omitted industry untouched.
      capture = adapter.capture_queries do
        companies.upsert_all(
          [{name: "Acme Corp", slug: "acme", created_at: t2, updated_at: t2}],
          unique_by: :companies_slug_key,
          returning: :*
        )
      end
      expect(capture.events.first.sql).not_to include("lock_version")
      expect(capture.events.first.sql).not_to include('EXCLUDED."created_at"')
      updated = capture.result.rows.first
      expect(updated.name).to eq("Acme Corp")
      expect(updated.industry).to eq("Tools")
      expect(updated.created_at).to eq(t1)
      expect(updated.updated_at).to eq(t2)

      # Stored generated columns recompute on conflict update without ever being assigned.
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE generated_people (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            email text NOT NULL UNIQUE,
            first_name text NOT NULL,
            last_name text NOT NULL,
            full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED
          )
        SQL
        people = build_model(adapter, :generated_people)
        first = people.upsert_all(
          [{email: "ada@example.com", first_name: "Ada", last_name: "Byron"}],
          unique_by: :email,
          returning: [:id, :full_name]
        ).rows.first
        expect(first).to eq({id: 1, full_name: "Ada Byron"})

        second = people.upsert_all(
          [{email: "ada@example.com", first_name: "Ada", last_name: "Lovelace"}],
          unique_by: :email,
          returning: [:id, :full_name]
        ).rows.first
        expect(second).to eq({id: 1, full_name: "Ada Lovelace"})

        raise ValueRecord::Rollback
      end
    end
  end

  it "rejects protected columns in update_only, unsupplied update_only columns, and empty writable update sets with zero writes" do
    with_users do |users, adapter, connection|
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE protected_items (
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            seq_no bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
            always_no bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
            code text NOT NULL UNIQUE,
            name text NOT NULL,
            upper_name text GENERATED ALWAYS AS (upper(name)) STORED,
            lock_version integer NOT NULL DEFAULT 0,
            created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP
          )
        SQL
        items = build_model(adapter, :protected_items)
        # Warm schema & unique index catalogs.
        items.upsert_all([{code: "seed", name: "Seed"}], unique_by: :code)

        row = {
          id: "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11",
          seq_no: 1,
          code: "c1",
          name: "Item",
          lock_version: 0,
          created_at: Time.utc(2025, 1, 1)
        }

        capture = adapter.capture_queries(include_transactions: true) do
          expect { items.upsert_all([row], unique_by: :code, update_only: [:upper_name]) }
            .to raise_error(ArgumentError, /generated.*upper_name/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:always_no]) }
            .to raise_error(ArgumentError, /identity.*always_no/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:seq_no]) }
            .to raise_error(ArgumentError, /identity.*seq_no/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:id]) }
            .to raise_error(ArgumentError, /primary key.*id/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:code]) }
            .to raise_error(ArgumentError, /conflict target.*code/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:created_at]) }
            .to raise_error(ArgumentError, /created_at/i)
          expect { items.upsert_all([row], unique_by: :code, update_only: [:lock_version]) }
            .to raise_error(ArgumentError, /lock_version/i)
          expect { items.upsert_all([{code: "c1", name: "Item"}], unique_by: :code, update_only: [:unknown_col]) }
            .to raise_error(ArgumentError, /Unknown column :unknown_col/)
          expect { items.upsert_all([{code: "c1", name: "Item"}], unique_by: :code, update_only: [:name, :name]) }
            .to raise_error(ArgumentError, /Duplicate column in update_only/)
          expect { items.upsert_all([{code: "c1", name: "Item"}], unique_by: :code, update_only: []) }
            .to raise_error(ArgumentError, /update_only cannot be empty/)
          expect { items.upsert_all([{code: "c1"}], unique_by: :code) }
            .to raise_error(ArgumentError, /No writable columns/i)
          expect { items.upsert_all([{code: "c1", lock_version: 0, created_at: Time.utc(2025, 1, 1)}], unique_by: :code) }
            .to raise_error(ArgumentError, /No writable columns/i)
          expect { items.upsert_all([{}], unique_by: :code) }
            .to raise_error(ArgumentError, /No writable columns/i)
          expect { items.upsert_all([{code: "c1", name: "Item", upper_name: "FORGED"}], unique_by: :code) }
            .to raise_error(ArgumentError, /generated.*upper_name/i)
          expect { items.upsert_all([{code: "c1", upper_name: "FORGED"}], unique_by: :code) }
            .to raise_error(ArgumentError, /generated.*upper_name/i)
          expect { items.upsert_all([{code: "c1", unknown_col: 1}], unique_by: :code) }
            .to raise_error(ArgumentError, /Unknown column :unknown_col/)
          expect { items.upsert_all([{code: "c1", name: "Item", always_no: 5}], unique_by: :code) }
            .to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*always_no/)

          # Unsupplied column in update_only is rejected before writing.
          expect { users.upsert_all([user("x@example.com")], unique_by: :email, update_only: [:bio]) }
            .to raise_error(ArgumentError, /bio.*must be present in rows/i)
          # Identity primary key on users rejects update_only: [:id].
          expect { users.upsert_all([user("x@example.com")], unique_by: :email, update_only: [:id]) }
            .to raise_error(ArgumentError, /primary key.*identity.*id/i)
        end

        expect(capture.application_events).to be_empty
        raise ValueRecord::Rollback
      end
    end
  end

  it "validates input shapes, unique_by, update_only, and configuration before issuing SQL" do
    with_users do |users, adapter|
      capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
        expect { users.upsert_all([]) }.to raise_error(ArgumentError, /unique_by/)
        [nil, {}, "row"].each do |input|
          expect { users.upsert_all(input, unique_by: :email) }.to raise_error(ArgumentError, /Array/)
        end
        [0, -1, false, "2", 1.5].each do |size|
          expect { users.upsert_all([], unique_by: :email, batch_size: size) }.to raise_error(ArgumentError, /batch_size/)
        end
        [nil, "", :"", [], 123, [123], [""], [:email, "email"]].each do |target|
          expect { users.upsert_all([], unique_by: target) }.to raise_error(ArgumentError)
        end
        [[], "", :"", 123, [123], [:first_name, "first_name"]].each do |cols|
          expect { users.upsert_all([], unique_by: :email, update_only: cols) }.to raise_error(ArgumentError)
        end
        expect { users.upsert_all([user("a"), nil], unique_by: :email) }.to raise_error(ArgumentError, /Hash/)
        expect { users.upsert_all([{123 => "invalid"}], unique_by: :email) }.to raise_error(ArgumentError, /String or Symbol/)
        expect { users.upsert_all([{"" => "invalid"}], unique_by: :email) }.to raise_error(ArgumentError, /empty/)
        expect { users.upsert_all([{:email => "a", "email" => "b"}], unique_by: :email) }.to raise_error(ArgumentError, /Duplicate.*email/)
        expect { users.upsert_all([user("a"), {first_name: "A", last_name: "B", bio: "C"}], unique_by: :email) }
          .to raise_error(ArgumentError, /missing.*email.*extra.*bio/i)
      end
      expect(capture.events).to be_empty

      unconfigured = Class.new(ValueRecord::Record) { extend ValueRecord::Persistence }
      expect { unconfigured.upsert_all([user("a")], unique_by: :email) }
        .to raise_error(ValueRecord::ConfigurationError, /adapter/)
      unconfigured.adapter = adapter
      expect { unconfigured.upsert_all([user("a")], unique_by: :email) }
        .to raise_error(ValueRecord::ConfigurationError, /table_name/)
    end
  end

  it "rejects unknown, non-unique, partial, expression, deferrable, and ambiguous conflict targets before writing" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE index_edge_cases (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            tenant_id integer NOT NULL,
            email text NOT NULL,
            lower_key text NOT NULL,
            deferred_code text NOT NULL,
            slug text NOT NULL UNIQUE,
            other_code text NOT NULL,
            name text NOT NULL,
            active boolean NOT NULL DEFAULT true,
            CONSTRAINT index_edge_cases_deferred_key UNIQUE (deferred_code) DEFERRABLE INITIALLY DEFERRED
          );
          CREATE INDEX idx_edge_name_non_unique ON index_edge_cases (name);
          CREATE UNIQUE INDEX idx_edge_partial_email ON index_edge_cases (email) WHERE active;
          CREATE UNIQUE INDEX idx_edge_expr_lower ON index_edge_cases (lower(lower_key));
          CREATE UNIQUE INDEX idx_edge_mixed_expr ON index_edge_cases (tenant_id, lower(lower_key));
          CREATE UNIQUE INDEX slug ON index_edge_cases (other_code);
        SQL
        edge = build_model(adapter, :index_edge_cases)
        row = {
          tenant_id: 1,
          email: "a@example.com",
          lower_key: "Key",
          deferred_code: "d1",
          slug: "s1",
          other_code: "o1",
          name: "Item"
        }

        capture = adapter.capture_queries(include_transactions: true) do
          # Unknown constraint/index/column
          expect { edge.upsert_all([row], unique_by: :no_such_constraint) }
            .to raise_error(ArgumentError, /Unknown unique constraint/i)
          expect { edge.upsert_all([row], unique_by: [:slug, :no_such_column]) }
            .to raise_error(ArgumentError, /Unknown column :no_such_column/)
          expect { edge.upsert_all([row], unique_by: [:tenant_id, :name]) }
            .to raise_error(ArgumentError, /No unique constraint or index/i)

          # Non-unique index
          expect { edge.upsert_all([row], unique_by: :idx_edge_name_non_unique) }
            .to raise_error(ArgumentError, /not unique/i)
          expect { edge.upsert_all([row], unique_by: :name) }
            .to raise_error(ArgumentError, /No unique constraint or index/i)
          expect { edge.upsert_all([row], unique_by: [:name]) }
            .to raise_error(ArgumentError, /No unique constraint or index/i)

          # Partial unique index (by index name, single column, and column array)
          expect { edge.upsert_all([row], unique_by: :idx_edge_partial_email) }
            .to raise_error(ArgumentError, /partial unique index/i)
          expect { edge.upsert_all([row], unique_by: :email) }
            .to raise_error(ArgumentError, /partial unique index/i)
          expect { edge.upsert_all([row], unique_by: [:email]) }
            .to raise_error(ArgumentError, /partial unique index/i)

          # Expression unique indexes (pure expression and mixed column + expression)
          expect { edge.upsert_all([row], unique_by: :idx_edge_expr_lower) }
            .to raise_error(ArgumentError, /expression unique index/i)
          expect { edge.upsert_all([row], unique_by: :idx_edge_mixed_expr) }
            .to raise_error(ArgumentError, /expression unique index/i)

          # Deferrable unique constraint
          expect { edge.upsert_all([row], unique_by: :index_edge_cases_deferred_key) }
            .to raise_error(ArgumentError, /deferrable/i)
          expect { edge.upsert_all([row], unique_by: :deferred_code) }
            .to raise_error(ArgumentError, /deferrable/i)

          # Ambiguous conflict target: :slug matches both index "slug" (on other_code) and column :slug
          expect { edge.upsert_all([row], unique_by: :slug) }
            .to raise_error(ArgumentError, /ambiguous/i)
        end

        expect(capture.application_events).to be_empty

        # Disambiguating the column with an explicit Array works cleanly.
        disambiguated = edge.upsert_all([row], unique_by: [:slug], returning: [:id, :slug, :name])
        expect(disambiguated.rows).to eq([{id: 1, slug: "s1", name: "Item"}])

        raise ValueRecord::Rollback
      end
    end
  end

  it "raises UniqueViolation without leaking binds and rolls back prior batches on conflict with another constraint" do
    with_users do |users, adapter, connection|
      existing = users.create!(first_name: "First", last_name: "User", email: "existing@example.com")

      # Conflict on primary key (id) while upserting on users_email_key.
      secret_email = "secret-other-constraint@example.com"
      rows = [
        {id: existing.id + 100, first_name: "Batch1", last_name: "Ok", email: "batch1@example.com"},
        {id: existing.id, first_name: "Conflict", last_name: "OnPK", email: secret_email}
      ]

      capture = adapter.capture_queries(include_transactions: true) do
        expect { users.upsert_all(rows, unique_by: :users_email_key, batch_size: 1) }
          .to raise_error(ValueRecord::UniqueViolation) do |error|
            expect(error.constraint_name).to eq("users_pkey")
            expect(error.message).not_to include(secret_email)
          end
      end

      expect(capture.application_events.map(&:failed?)).to eq([false, true])
      expect(capture.transaction_events.map(&:sql)).to eq(%w[BEGIN ROLLBACK])
      expect(connection.exec("SELECT email FROM users ORDER BY id").values).to eq([["existing@example.com"]])

      # Also verify conflict on a second non-PK UNIQUE column when targeting a different UNIQUE column.
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE dual_unique (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            email text NOT NULL UNIQUE,
            slug text NOT NULL UNIQUE,
            name text NOT NULL
          )
        SQL
        dual = build_model(adapter, :dual_unique)
        dual.upsert_all([{email: "one@example.com", slug: "shared-slug", name: "One"}], unique_by: :email)

        secret_slug = "shared-slug"
        expect {
          dual.upsert_all(
            [{email: "two@example.com", slug: secret_slug, name: "Two"}],
            unique_by: :email
          )
        }.to raise_error(ValueRecord::UniqueViolation) do |error|
          expect(error.constraint_name).to eq("dual_unique_slug_key")
          expect(error.message).not_to include(secret_slug)
        end

        raise ValueRecord::Rollback
      end
    end
  end

  it "supports all returning modes, keyless defaults, and rejects invalid returning columns before writing" do
    with_users do |users, adapter, connection|
      # Default nil returns primary key hashes.
      default_result = users.upsert_all([user("r1@example.com")], unique_by: :email)
      expect(default_result.count).to eq(1)
      expect(default_result.rows).to eq([{id: 1}]).and be_frozen
      expect(default_result.rows.first).to be_frozen

      # Explicit column list / single column returns typed frozen hashes.
      list_result = users.upsert_all([user("r1@example.com", first_name: "Updated")], unique_by: :email, returning: [:id, "email", :lock_version])
      expect(list_result.rows).to eq([{id: 1, email: "r1@example.com", lock_version: 1}])
      expect(list_result.rows.first.fetch(:email)).to be_frozen

      # :* and true return frozen persisted snapshots.
      [:*, true].each_with_index do |mode, idx|
        snap = users.upsert_all([user("r1@example.com", first_name: "Snap#{idx}")], unique_by: :email, returning: mode).rows.first
        expect(snap).to be_an_instance_of(users).and be_persisted.and be_frozen
        expect(snap.changes).to eq({})
        expect(snap.first_name).to eq("Snap#{idx}")
      end

      # false and [] omit RETURNING while still counting affected rows.
      [false, []].each do |mode|
        capture = adapter.capture_queries do
          users.upsert_all([user("r1@example.com", first_name: "Quiet")], unique_by: :email, returning: mode)
        end
        expect(capture.events.first.sql).not_to include("RETURNING")
        expect(capture.result.count).to eq(1)
        expect(capture.result.rows).to eq([]).and be_frozen
      end

      # Keyless table with unique constraint defaults to no RETURNING.
      adapter.transaction do
        connection.exec("CREATE TABLE keyless_settings (key text NOT NULL UNIQUE, value text NOT NULL)")
        settings = build_model(adapter, :keyless_settings)
        capture = adapter.capture_queries do
          settings.upsert_all([{key: "theme", value: "dark"}], unique_by: :key)
        end
        expect(capture.events.first.sql).not_to include("RETURNING")
        expect(capture.result.count).to eq(1)
        expect(capture.result.rows).to eq([]).and be_frozen

        # Invalid returning columns fail before writing.
        invalid_capture = adapter.capture_queries do
          [[:key, :missing], [:key, "key"], 1, [nil], ""].each do |returning|
            expect { settings.upsert_all([{key: "theme", value: "light"}], unique_by: :key, returning:) }
              .to raise_error(ArgumentError)
          end
        end
        expect(invalid_capture.events).to be_empty

        raise ValueRecord::Rollback
      end
    end
  end

  it "chunks batches by batch_size and the 65,535-parameter limit, joins caller transactions, and validates all batches upfront" do
    with_users do |users, adapter, connection|
      # Forced small batch_size across 5 rows -> 3 statements inside a single transaction.
      rows = Array.new(5) { |i| user("batch#{i}@example.com", first_name: "V1") }
      first_capture = adapter.capture_queries(include_transactions: true) do
        users.upsert_all(rows, unique_by: :users_email_key, batch_size: 2, returning: :id)
      end
      expect(first_capture.application_events.map(&:bind_count)).to eq([6, 6, 3])
      expect(first_capture.transaction_events.map(&:sql)).to eq(%w[BEGIN COMMIT])
      expect(first_capture.result.count).to eq(5)
      expect(first_capture.result.rows).to eq((1..5).map { |id| {id:} })

      # Re-run batched update joins caller's transaction cleanly.
      rerun_rows = Array.new(5) { |i| user("batch#{i}@example.com", first_name: "V2") }
      joined_capture = adapter.capture_queries(include_transactions: true) do
        adapter.transaction do
          result = users.upsert_all(rerun_rows, unique_by: :users_email_key, batch_size: 2, returning: [:id, :lock_version])
          expect(result.rows).to eq((1..5).map { |id| {id:, lock_version: 1} })
          raise ValueRecord::Rollback
        end
      end
      expect(joined_capture.transaction_events.map(&:sql)).to eq(%w[BEGIN ROLLBACK])
      expect(connection.exec("SELECT DISTINCT first_name FROM users").values).to eq([["V1"]])

      # CastError in a later batch aborts with zero queries and leaves input unmutated/unfrozen.
      secret = +"not-an-integer"
      bad_rows = [user("ok@example.com").merge(lock_version: 0), user("bad@example.com").merge(lock_version: secret)]
      err_capture = adapter.capture_queries(include_transactions: true) do
        expect { users.upsert_all(bad_rows, unique_by: :email, batch_size: 1) }
          .to raise_error(ValueRecord::Types::CastError) do |error|
            expect(error.field).to eq(:lock_version)
            expect(error.message).not_to include(secret)
          end
      end
      expect(err_capture.events).to be_empty
      expect(bad_rows).not_to be_frozen
      expect(bad_rows.last).not_to be_frozen
      expect(secret).not_to be_frozen

      # Parameter cap at 65,535 on wide tables.
      adapter.transaction do
        row = (1..255).to_h { |i| ["col#{i}", i] }
        columns = ["col1 integer NOT NULL UNIQUE", *(2..255).map { |i| "col#{i} integer" }].join(", ")
        connection.exec("CREATE TABLE wide_upserts (#{columns})")
        wide = build_model(adapter, :wide_upserts)
        wide_rows = Array.new(258) { |idx| row.merge("col1" => idx + 1) }

        [nil, 500].each do |batch_size|
          wide_capture = adapter.capture_queries { wide.upsert_all(wide_rows, unique_by: :col1, batch_size:, returning: false) }
          expect(wide_capture.events.map(&:bind_count)).to eq([65_535, 255])
          expect(wide_capture.result.count).to eq(258)
        end

        raise ValueRecord::Rollback
      end
    end
  end

  it "handles schema-qualified tables, special column names, custom codecs, and never freezes or mutates caller inputs" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        schema = connection.exec("SELECT current_schema()").getvalue(0, 0)
        qualified_users = build_model(adapter, "#{schema}.users")

        name = +"Ada"
        row = {"first_name" => name, "last_name" => "Lee", "email" => "qualified@example.com"}
        rows = [row]

        first = qualified_users.upsert_all(rows, unique_by: :users_email_key, returning: [:id, :lock_version])
        second = qualified_users.upsert_all(rows, unique_by: :users_email_key, returning: [:id, :lock_version])
        expect(first.rows).to eq([{id: 1, lock_version: 0}])
        expect(second.rows).to eq([{id: 1, lock_version: 1}])
        expect(rows).not_to be_frozen
        expect(row).not_to be_frozen
        expect(name).not_to be_frozen

        # Special column names ("*" and embedded double quote) + deeply frozen return values.
        connection.exec('CREATE TABLE upsert_payloads (key text NOT NULL UNIQUE, "*" jsonb, "display""name" text)')
        payloads = build_model(adapter, "#{schema}.upsert_payloads")
        label = +"tag"
        payload = {tags: [label]}
        res = payloads.upsert_all(
          [{:key => "k1", "*" => payload, 'display"name' => "v1"}],
          unique_by: :key,
          returning: ["*", 'display"name']
        )
        expect(res.rows).to eq([{"*": {"tags" => ["tag"]}, 'display"name': "v1"}])
        expect(res.rows.first.fetch(:*).fetch("tags")).to be_frozen
        expect(payload).not_to be_frozen
        expect(payload.fetch(:tags)).not_to be_frozen
        expect(label).not_to be_frozen

        # Custom type_registry encodes binds and decodes returning values.
        codec = Class.new(ValueRecord::Types::TextCodec) do
          def deserialize(value, field: nil)
            super&.downcase
          end

          private

          def encode(value)
            value.upcase
          end
        end.new(:text)
        qualified_users.type_registry = ValueRecord::Types.default_registry.register(codec:, oid: 25)
        custom = qualified_users.upsert_all(
          [user("Mixed@Example.com", first_name: "NewName")],
          unique_by: :email,
          returning: [:id, :first_name, :email]
        )
        custom_id = custom.rows.first.fetch(:id)
        expect(connection.exec_params("SELECT first_name, email FROM users WHERE id = $1", [custom_id]).values)
          .to eq([["NEWNAME", "MIXED@EXAMPLE.COM"]])
        expect(custom.rows).to eq([{id: custom_id, first_name: "newname", email: "mixed@example.com"}])

        raise ValueRecord::Rollback
      end
    end
  end
end
