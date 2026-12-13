# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/associations"
require "value_record/schema"
require "value_record/types"

RSpec.describe "Schema, JSON, and Associations P2 hardening" do
  describe "1. Schema::Introspector virtual generated columns" do
    def catalog_row(attname:, attnum:, attgenerated:, expression: nil, key_position: nil)
      {
        "nspname" => "public",
        "relname" => "widgets",
        "relkind" => "r",
        "table_oid" => 12_345,
        "attname" => attname,
        "attnum" => attnum,
        "oid" => 25,
        "atttypmod" => -1,
        "attndims" => 0,
        "typname" => "text",
        "sql_type" => "text",
        "base_sql_type" => "text",
        "nullable" => true,
        "attidentity" => "",
        "attgenerated" => attgenerated,
        "expression" => expression,
        "key_position" => key_position,
        "is_unique" => false
      }
    end

    it "classifies PostgreSQL 18 virtual ('v') and stored ('s') generated columns as generated while keeping '' writable" do
      rows = [
        catalog_row(attname: "id", attnum: 1, attgenerated: "", expression: nil, key_position: 1),
        catalog_row(attname: "label", attnum: 2, attgenerated: "", expression: "'untitled'::text"),
        catalog_row(attname: "stored_slug", attnum: 3, attgenerated: "s", expression: "lower(label)"),
        catalog_row(attname: "virtual_slug", attnum: 4, attgenerated: "v", expression: "upper(label)")
      ]
      result = Struct.new(:hashes).new(rows)
      adapter = instance_double(ValueRecord::Adapter)
      allow(adapter).to receive(:execute).and_return(result)

      introspector = ValueRecord::Schema::Introspector.new(adapter)
      table = introspector.inspect_table("widgets")

      label = table.column!(:label)
      expect(label).not_to be_generated
      expect(label).to have_attributes(generated: nil, generated_sql: nil, default_sql: "'untitled'::text")
      expect(label.has_default?).to be(true)

      stored = table.column!(:stored_slug)
      expect(stored).to be_generated
      expect(stored).to have_attributes(generated: :stored, generated_sql: "lower(label)", default_sql: nil)
      expect(stored.has_default?).to be(true)

      virtual = table.column!(:virtual_slug)
      expect(virtual).to be_generated
      expect(virtual).to have_attributes(generated: :virtual, generated_sql: "upper(label)", default_sql: nil)
      expect(virtual.has_default?).to be(true)
    end
  end

  describe "2. Schema::Cache#fetch StopIteration propagation" do
    it "propagates StopIteration from a custom introspector, notifies concurrent waiters, and cleans up inflight state" do
      recovered = ValueRecord::Schema::TableMetadata.new(
        schema: "public", name: "widgets", relation_kind: :table, columns: [], primary_key: nil
      )
      started = Queue.new
      release = Queue.new
      calls_mutex = Mutex.new
      calls = 0

      introspector = Class.new do
        define_method(:inspect_table) do |_table_name, **|
          call_number = calls_mutex.synchronize { calls += 1 }
          if call_number == 1
            started << :started
            release.pop
            raise StopIteration, "custom introspector exhausted"
          end

          recovered
        end
      end.new

      cache = ValueRecord::Schema::Cache.new(introspector)

      owner_thread = Thread.new do
        cache.fetch("widgets")
      rescue StopIteration => error
        error
      end
      expect(started.pop(timeout: 5)).to eq(:started)

      waiter_ready = Queue.new
      waiter_thread = Thread.new do
        waiter_ready << :ready
        begin
          cache.fetch("widgets")
        rescue StopIteration => error
          error
        end
      end
      waiter_ready.pop(timeout: 5)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
      Thread.pass until waiter_thread.status == "sleep" || !waiter_thread.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      release << :go

      owner_result = owner_thread.value
      waiter_result = waiter_thread.value

      expect(owner_result).to be_a(StopIteration)
      expect(owner_result.message).to eq("custom introspector exhausted")
      expect(waiter_result).to be_a(StopIteration)
      expect(cache.cached?("widgets")).to be(false)
      expect(cache.size).to eq(0)

      # Subsequent fetch succeeds cleanly because single-flight state was cleaned up.
      expect(cache.fetch("widgets")).to equal(recovered)
      expect(calls).to eq(2)
      expect(cache.cached?("widgets")).to be(true)
    end
  end

  describe "3. Schema::Cache#invalidate unqualified and qualified schema matching" do
    def build_stub_introspector(default_resolved_schema: "public")
      calls = Hash.new(0)
      Class.new do
        define_method(:inspect_table) do |table_name, schema: nil, primary_key: nil|
          resolved_schema = schema || default_resolved_schema
          calls[[schema, table_name.to_s]] += 1
          ValueRecord::Schema::TableMetadata.new(
            schema: resolved_schema,
            name: table_name.to_s,
            relation_kind: :table,
            columns: [],
            primary_key:
          )
        end

        define_method(:calls) { calls }
      end.new
    end

    it "invalidates schema-qualified and unqualified entries and evicts fast_entries on unqualified invalidate('table')" do
      introspector = build_stub_introspector(default_resolved_schema: "public")
      cache = ValueRecord::Schema::Cache.new(introspector)

      public_users = cache.fetch("public.users")
      app_users = cache.fetch("app.users")
      unqualified_users = cache.fetch("users")
      public_posts = cache.fetch("public.posts")

      expect(cache.cached?("public.users")).to be(true)
      expect(cache.cached?("app.users")).to be(true)
      expect(cache.cached?("users")).to be(true)
      expect(cache.cached?("public.posts")).to be(true)
      expect(cache.size).to eq(4)

      # Warm fast-path read returns cached metadata without re-introspecting.
      expect(cache.fetch("users")).to equal(unqualified_users)
      expect(introspector.calls[[nil, "users"]]).to eq(1)

      cache.invalidate("users")

      expect(cache.cached?("public.users")).to be(false)
      expect(cache.cached?("app.users")).to be(false)
      expect(cache.cached?("users")).to be(false)
      expect(cache.cached?("public.posts")).to be(true)
      expect(cache.size).to eq(1)

      # Re-fetching must re-introspect (proving @fast_entries was also evicted).
      reloaded_unqualified = cache.fetch("users")
      reloaded_public = cache.fetch("public.users")
      expect(reloaded_unqualified).not_to equal(unqualified_users)
      expect(reloaded_public).not_to equal(public_users)
      expect(cache.fetch("public.posts")).to equal(public_posts)
      expect(introspector.calls[[nil, "users"]]).to eq(2)
      expect(introspector.calls[["public", "users"]]).to eq(2)
      expect(introspector.calls[["app", "users"]]).to eq(1)
      expect(app_users.schema).to eq("app")
    end

    it "evicts only the matching schema and matching unqualified entry on qualified invalidate('app.users')" do
      introspector = build_stub_introspector(default_resolved_schema: "app")
      cache = ValueRecord::Schema::Cache.new(introspector)

      public_users = cache.fetch("public.users")
      app_users = cache.fetch("app.users")
      unqualified_users = cache.fetch("users")

      cache.invalidate("app.users")

      expect(cache.cached?("app.users")).to be(false)
      expect(cache.cached?("users")).to be(false)
      expect(cache.cached?("public.users")).to be(true)
      expect(cache.size).to eq(1)

      # Fast-path read for unqualified "users" must re-introspect while "public.users" stays cached.
      expect(cache.fetch("public.users")).to equal(public_users)
      expect(cache.fetch("users")).not_to equal(unqualified_users)
      expect(cache.fetch("app.users")).not_to equal(app_users)
      expect(introspector.calls[["public", "users"]]).to eq(1)
      expect(introspector.calls[["app", "users"]]).to eq(2)
      expect(introspector.calls[[nil, "users"]]).to eq(2)
    end
  end

  describe "4. Types::JsonCodec duplicate keys and deep nesting" do
    def deep_array_json(depth, leaf = "42")
      ("[" * depth) + leaf + ("]" * depth)
    end

    def deep_object_json(depth, leaf = "42")
      ('{"a":' * depth) + leaf + ("}" * depth)
    end

    def unwrap_depth(value, key: nil)
      depth = 0
      current = value
      while key ? current.is_a?(Hash) : current.is_a?(Array)
        expect(current).to be_frozen
        current = key ? current.fetch(key) : current.first
        depth += 1
      end
      [depth, current]
    end

    it "deserializes duplicate keys (last key wins) and nesting > 100 while still rejecting malformed JSON" do
      json_codec = ValueRecord::Types::JsonCodec.new(:json)
      jsonb_codec = ValueRecord::Types::JsonCodec.new(:jsonb)

      [json_codec, jsonb_codec].each do |codec|
        dup_simple = codec.deserialize('{"a":1,"a":2}')
        expect(dup_simple).to eq({"a" => 2}).and be_frozen

        dup_nested = codec.deserialize('{"x":{"k":1,"k":2},"x":{"k":3,"k":4}}')
        expect(dup_nested).to eq({"x" => {"k" => 4}}).and be_frozen
        expect(dup_nested.fetch("x")).to be_frozen

        deep_arr = codec.deserialize(deep_array_json(120))
        expect(unwrap_depth(deep_arr)).to eq([120, 42])

        deep_obj = codec.deserialize(deep_object_json(120))
        expect(unwrap_depth(deep_obj, key: "a")).to eq([120, 42])

        expect { codec.deserialize('{"a":}', field: :payload) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error).to have_attributes(field: :payload, cause: nil)
        end
        expect { codec.deserialize(deep_array_json(600), field: :payload) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error).to have_attributes(field: :payload, cause: nil)
        end
      end
    end

    it "reads valid PostgreSQL 17 json and jsonb rows with duplicate keys and 120-level nesting" do
      TestSupport::TestDatabase.ensure_database!
      TestSupport::TestDatabase.with_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec("BEGIN")
        begin
          connection.exec(<<~SQL)
            CREATE TEMP TABLE deep_json_p2 (
              id integer PRIMARY KEY,
              raw_doc json,
              bin_doc jsonb
            ) ON COMMIT DROP;
          SQL
          connection.exec_params(
            "INSERT INTO deep_json_p2 (id, raw_doc, bin_doc) VALUES (1, $1::json, $1::jsonb), (2, $2::json, $2::jsonb), (3, $3::json, $3::jsonb)",
            ['{"a":1,"a":2}', deep_array_json(120), deep_object_json(120)]
          )

          model = Class.new(ValueRecord::Record) do
            table_name :deep_json_p2
            self.adapter = adapter
          end

          rows = model.order(:id).to_a
          expect(rows[0].raw_doc).to eq({"a" => 2}).and be_frozen
          expect(rows[0].bin_doc).to eq({"a" => 2}).and be_frozen

          expect(unwrap_depth(rows[1].raw_doc)).to eq([120, 42])
          expect(unwrap_depth(rows[1].bin_doc)).to eq([120, 42])

          expect(unwrap_depth(rows[2].raw_doc, key: "a")).to eq([120, 42])
          expect(unwrap_depth(rows[2].bin_doc, key: "a")).to eq([120, 42])

          plucked = model.order(:id).pluck(:raw_doc, :bin_doc)
          expect(plucked[0]).to eq([{"a" => 2}, {"a" => 2}])
          expect(unwrap_depth(plucked[1][0])).to eq([120, 42])
          expect(unwrap_depth(plucked[1][1])).to eq([120, 42])
        ensure
          connection.exec("ROLLBACK") unless connection.finished?
        end
      end
    end
  end

  describe "5. Associations::Reflection#resolve_target enclosing namespace walk" do
    def stub_model(name)
      stub_const(name, Class.new(ValueRecord::Record).extend(ValueRecord::Associations::Declarations))
    end

    it "walks enclosing parent namespaces from innermost to outermost before Object, while honoring explicit :: prefixes" do
      top_account = stub_model("Account")
      top_currency = stub_model("Currency")
      outer_account = stub_model("OuterApp::Account")
      outer_wallet = stub_model("OuterApp::Wallet")
      outer_invoice = stub_model("OuterApp::Invoice")
      nested_invoice = stub_model("OuterApp::Nested::Invoice")
      outer_billing_ledger = stub_model("OuterApp::Billing::Ledger")
      stub_model("Billing::Ledger")

      entry = stub_model("OuterApp::Nested::Entry")
      entry.belongs_to :account
      entry.belongs_to :wallet
      entry.belongs_to :named_account, class_name: "Account"
      entry.belongs_to :global_account, class_name: "::Account"
      entry.belongs_to :invoice
      entry.belongs_to :currency
      entry.belongs_to :ledger, class_name: "Billing::Ledger"

      deep_item = stub_model("OuterApp::Nested::Deep::LineItem")
      deep_item.belongs_to :account

      expect(entry.reflect_on_association(:account).target_class).to be(outer_account)
      expect(entry.reflect_on_association(:wallet).target_class).to be(outer_wallet)
      expect(entry.reflect_on_association(:named_account).target_class).to be(outer_account)
      expect(entry.reflect_on_association(:global_account).target_class).to be(top_account)
      expect(entry.reflect_on_association(:invoice).target_class).to be(nested_invoice)
      expect(outer_invoice).not_to be(nested_invoice)
      expect(entry.reflect_on_association(:currency).target_class).to be(top_currency)
      expect(entry.reflect_on_association(:ledger).target_class).to be(outer_billing_ledger)
      expect(deep_item.reflect_on_association(:account).target_class).to be(outer_account)
    end

    it "does not perform ancestor constant lookup on intermediate enclosing namespaces" do
      base_ns = stub_const("BaseNamespace", Class.new)
      stub_model("BaseNamespace::InheritedTarget")
      stub_const("SubNamespace", Class.new(base_ns))
      entry = stub_model("SubNamespace::Nested::Entry")
      entry.belongs_to :inherited_target

      expect { entry.reflect_on_association(:inherited_target).target_class }
        .to raise_error(ValueRecord::Associations::TargetClassNotFoundError, /InheritedTarget/)

      top_target = stub_model("InheritedTarget")
      expect(entry.reflect_on_association(:inherited_target).target_class).to be(top_target)
    end
  end

  describe "6. Associations::Naming.singularize suffix rules" do
    it "singularizes -ouses, -aches/-ches, -zes, and -ies words cleanly without regressing standard plurals" do
      expectations = {
        # -ouses / -uses
        "houses" => "house",
        "warehouses" => "warehouse",
        "spouses" => "spouse",
        "mouses" => "mouse",
        "uses" => "use",
        "causes" => "cause",
        # -che + s
        "caches" => "cache",
        "schema_caches" => "schema_cache",
        "niches" => "niche",
        "avalanches" => "avalanche",
        "psyches" => "psyche",
        "stomachaches" => "stomachache",
        "headaches" => "headache",
        # -ze + s / -se + s
        "sizes" => "size",
        "shirt_sizes" => "shirt_size",
        "prizes" => "prize",
        "mazes" => "maze",
        "gazes" => "gaze",
        "blazes" => "blaze",
        "phases" => "phase",
        # -ie + s
        "movies" => "movie",
        "home_movies" => "home_movie",
        "cookies" => "cookie",
        "session_cookies" => "session_cookie",
        "zombies" => "zombie",
        "calories" => "calorie",
        "genies" => "genie",
        "rookies" => "rookie",
        "brownies" => "brownie",
        "selfies" => "selfie",
        "veggies" => "veggie",
        "boogies" => "boogie",
        "goalies" => "goalie",
        "walkies" => "walkie",
        "talkies" => "talkie",
        "caddies" => "caddie",
        "birdies" => "birdie",
        "oldies" => "oldie",
        "indies" => "indie",
        "undies" => "undie",
        "hoodies" => "hoodie",
        "foodies" => "foodie",
        "aunties" => "auntie",
        "sweeties" => "sweetie",
        "cuties" => "cutie",
        "sorties" => "sortie",
        # Preserved standard -es / -ies / uninflected words
        "statuses" => "status",
        "buses" => "bus",
        "boxes" => "box",
        "buzzes" => "buzz",
        "quizzes" => "quiz",
        "batches" => "batch",
        "matches" => "match",
        "watches" => "watch",
        "branches" => "branch",
        "beaches" => "beach",
        "coaches" => "coach",
        "dishes" => "dish",
        "wishes" => "wish",
        "entries" => "entry",
        "categories" => "category",
        "stories" => "story",
        "replies" => "reply",
        "companies" => "company",
        "treaties" => "treaty",
        "parties" => "party",
        "burgundies" => "burgundy",
        "addresses" => "address",
        "classes" => "class",
        "series" => "series",
        "species" => "species"
      }

      expectations.each do |plural, expected_singular|
        expect(ValueRecord::Associations::Naming.singularize(plural)).to eq(expected_singular),
          "expected singularize(#{plural.inspect}) to be #{expected_singular.inspect}"
      end
    end

    it "resolves has_many :houses, :caches, :movies, :sizes, and :cookies without explicit class_name" do
      owner = stub_const("Owner", Class.new(ValueRecord::Record).extend(ValueRecord::Associations::Declarations))
      {
        houses: "House",
        caches: "Cache",
        movies: "Movie",
        sizes: "Size",
        cookies: "Cookie"
      }.each do |assoc_name, class_name|
        target = stub_const(class_name, Class.new(ValueRecord::Record))
        owner.has_many assoc_name
        reflection = owner.reflect_on_association(assoc_name)
        expect(reflection.class_name).to eq(class_name)
        expect(reflection.target_class).to be(target)
        expect(reflection.table_name).to eq(assoc_name.to_s)
      end
    end
  end
end
