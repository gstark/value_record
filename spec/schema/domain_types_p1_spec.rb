# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PostgreSQL domain base-type resolution" do
  before(:context) { TestSupport::TestDatabase.setup! }

  def with_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.transaction do
        yield adapter, connection
        raise ValueRecord::Rollback
      end
    end
  end

  def build_model(adapter, table_name, primary_key: nil)
    model = Class.new(ValueRecord::Record)
    model.table_name = table_name
    model.adapter = adapter
    model.primary_key = primary_key unless primary_key.nil?
    model
  end

  describe "information_schema.sql_sizing built-in domains" do
    it "resolves cardinal_number and character_data in a single cold catalog query and supports reads and batching" do
      with_adapter do |adapter, _conn|
        introspector = ValueRecord::Schema::Introspector.new(adapter)
        cold = adapter.capture_queries(include_schema: true) do
          introspector.inspect_table("information_schema.sql_sizing")
        end
        expect(cold.count).to eq(1)

        table = cold.result
        sizing_id = table.column!(:sizing_id)
        sizing_name = table.column!(:sizing_name)
        expect(sizing_id).to have_attributes(
          oid: 23,
          type_name: "int4",
          sql_type: "information_schema.cardinal_number",
          base_sql_type: "information_schema.cardinal_number",
          type_modifier: -1
        )
        expect(sizing_name).to have_attributes(
          oid: 1043,
          type_name: "varchar",
          sql_type: "information_schema.character_data",
          base_sql_type: "information_schema.character_data",
          type_modifier: -1
        )

        sizing = build_model(adapter, "information_schema.sql_sizing", primary_key: :sizing_id)
        cold_schema = adapter.capture_queries(include_schema: true) { sizing.table_metadata }
        expect(cold_schema.schema_events.size).to eq(1)
        warm_schema = adapter.capture_queries(include_schema: true) { sizing.table_metadata }
        expect(warm_schema.schema_events.size).to eq(0)

        first_row = sizing.first
        expect(first_row).to be_a(sizing)
        expect(first_row.sizing_id).to be_a(Integer)
        expect(first_row.sizing_name).to be_a(String)

        found = sizing.find(first_row.sizing_id)
        expect(found.sizing_id).to eq(first_row.sizing_id)
        expect(found.sizing_name).to eq(first_row.sizing_name)

        matched = sizing.where(sizing_id: first_row.sizing_id, sizing_name: first_row.sizing_name).to_a
        expect(matched.map(&:sizing_id)).to eq([first_row.sizing_id])
        expect(sizing.where(sizing_id: first_row.sizing_id).exists?).to be(true)
        expect(sizing.where(sizing_id: -999_999).exists?).to be(false)

        adapter.execute("CREATE TEMP VIEW vr_sql_sizing_view AS SELECT * FROM information_schema.sql_sizing")
        sizing_view = build_model(adapter, "vr_sql_sizing_view", primary_key: :sizing_id)
        batched = sizing_view.find_each(batch_size: 10).map(&:sizing_id)
        expect(batched).to eq(batched.sort)
        expect(batched).to include(first_row.sizing_id)
        expect(batched.size).to be > 10
      end
    end
  end

  describe "user-defined scalar, extension, typmod, and nested domains" do
    it "supports create!, find, first, where, exists?, update!, delete!, upsert_all, and batching" do
      with_adapter do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        conn.exec(<<~SQL)
          CREATE DOMAIN vr_pos_int AS integer CHECK (VALUE > 0);
          CREATE DOMAIN vr_email AS citext;
          CREATE DOMAIN vr_base_text AS varchar(10);
          CREATE DOMAIN vr_nested_text AS vr_base_text;
          CREATE DOMAIN vr_money AS numeric(10, 2);
          CREATE TABLE vr_domain_accounts (
            id vr_pos_int PRIMARY KEY,
            email vr_email NOT NULL UNIQUE,
            code vr_nested_text,
            balance vr_money NOT NULL DEFAULT 0
          );
        SQL

        accounts = build_model(adapter, :vr_domain_accounts)

        cold_schema = adapter.capture_queries(include_schema: true) { accounts.table_metadata }
        expect(cold_schema.schema_events.size).to eq(1)
        warm_schema = adapter.capture_queries(include_schema: true) { accounts.table_metadata }
        expect(warm_schema.schema_events.size).to eq(0)

        meta = accounts.table_metadata
        expect(meta.column!(:id)).to have_attributes(oid: 23, type_name: "int4", sql_type: "vr_pos_int", type_modifier: -1)
        expect(meta.column!(:email)).to have_attributes(type_name: "citext", sql_type: "vr_email", type_modifier: -1)
        expect(meta.column!(:code)).to have_attributes(oid: 1043, type_name: "varchar", sql_type: "vr_nested_text", type_modifier: 14)
        expect(meta.column!(:balance)).to have_attributes(oid: 1700, type_name: "numeric", sql_type: "vr_money", type_modifier: 655366)

        a1 = accounts.create!(id: 1, email: "Alice@Example.com", code: "ALPHA", balance: BigDecimal("12.34"))
        accounts.create!(id: 2, email: "bob@example.com", code: "BETA", balance: BigDecimal("56.78"))
        a3 = accounts.create!(id: 3, email: "charlie@example.com", code: "GAMMA", balance: BigDecimal("90.00"))

        expect(a1).to have_attributes(id: 1, email: "Alice@Example.com", code: "ALPHA", balance: BigDecimal("12.34"))
        expect(accounts.first.id).to eq(1)
        expect(accounts.find(2).email).to eq("bob@example.com")
        expect(accounts.where(email: "alice@example.com").exists?).to be(true)
        expect(accounts.where(code: "BETA").first.id).to eq(2)
        expect(accounts.where(id: 999).exists?).to be(false)

        updated = accounts.update!(a1.with(code: "ALPHA2", balance: BigDecimal("25.50")))
        expect(updated).to have_attributes(id: 1, code: "ALPHA2", balance: BigDecimal("25.50"))
        expect(accounts.find(1).balance).to eq(BigDecimal("25.50"))

        upserted = accounts.upsert_all(
          [
            {id: 2, email: "BOB@EXAMPLE.COM", code: "BETA2", balance: BigDecimal("60.00")},
            {id: 4, email: "dana@example.com", code: "DELTA", balance: BigDecimal("10.00")}
          ],
          unique_by: :email,
          returning: [:id, :code]
        )
        expect(upserted.rows).to contain_exactly({id: 2, code: "BETA2"}, {id: 4, code: "DELTA"})

        expect(accounts.find_each(batch_size: 2).map(&:id)).to eq([1, 2, 3, 4])
        expect(accounts.find_in_batches(batch_size: 2).map { |batch| batch.map(&:id) }).to eq([[1, 2], [3, 4]])

        accounts.delete!(a3)
        expect(accounts.where(id: 3).exists?).to be(false)
        expect(accounts.find_each(batch_size: 2).map(&:id)).to eq([1, 2, 4])
      end
    end

    it "supports keyset batching on tables with a citext domain primary key" do
      with_adapter do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        conn.exec(<<~SQL)
          CREATE DOMAIN vr_email_pk AS citext;
          CREATE TABLE vr_email_directory (
            email vr_email_pk PRIMARY KEY,
            label text NOT NULL
          );
        SQL

        directory = build_model(adapter, :vr_email_directory)
        directory.create!(email: "charlie@example.com", label: "C")
        directory.create!(email: "Alice@Example.com", label: "A")
        directory.create!(email: "bob@example.com", label: "B")

        expect(directory.first.email).to eq("Alice@Example.com")
        expect(directory.find("ALICE@EXAMPLE.COM").label).to eq("A")
        expect(directory.where(email: "BOB@example.com").exists?).to be(true)

        expect(directory.find_each(batch_size: 2).map(&:email)).to eq([
          "Alice@Example.com",
          "bob@example.com",
          "charlie@example.com"
        ])
        expect(directory.find_in_batches(batch_size: 2, order: :desc).map { |b| b.map(&:email) }).to eq([
          ["charlie@example.com", "bob@example.com"],
          ["Alice@Example.com"]
        ])
      end
    end
  end

  describe "domain arrays, domains over arrays, and domain constraints" do
    it "round-trips arrays of domains, domains over arrays, and domains over arrays of domains" do
      with_adapter do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        conn.exec(<<~SQL)
          CREATE DOMAIN vr_pos_int AS integer CHECK (VALUE > 0);
          CREATE DOMAIN vr_email AS citext;
          CREATE DOMAIN vr_base_code AS varchar(8);
          CREATE DOMAIN vr_nested_code AS vr_base_code;
          CREATE DOMAIN vr_int_arr AS integer[];
          CREATE DOMAIN vr_jsonb_matrix AS jsonb[][];
          CREATE DOMAIN vr_pos_ints AS vr_pos_int[];
          CREATE TABLE vr_domain_arrays (
            id vr_pos_int PRIMARY KEY,
            emails vr_email[] NOT NULL,
            nums vr_pos_int[] NOT NULL,
            codes vr_nested_code[],
            int_arr vr_int_arr,
            matrix vr_jsonb_matrix,
            pos_ints vr_pos_ints
          );
        SQL

        items = build_model(adapter, :vr_domain_arrays)
        meta = items.table_metadata
        expect(meta.column!(:emails)).to have_attributes(type_name: "_citext", sql_type: "vr_email[]", dimensions: 1)
        expect(meta.column!(:nums)).to have_attributes(type_name: "_int4", sql_type: "vr_pos_int[]", dimensions: 1)
        expect(meta.column!(:codes)).to have_attributes(type_name: "_varchar", sql_type: "vr_nested_code[]", type_modifier: 12, dimensions: 1)
        expect(meta.column!(:int_arr)).to have_attributes(oid: 1007, type_name: "_int4", sql_type: "vr_int_arr", dimensions: 1)
        expect(meta.column!(:matrix)).to have_attributes(oid: 3807, type_name: "_jsonb", sql_type: "vr_jsonb_matrix", dimensions: 2)
        expect(meta.column!(:pos_ints)).to have_attributes(type_name: "_int4", sql_type: "vr_pos_ints", dimensions: 1)

        created = items.create!(
          id: 1,
          emails: ["Alice@Example.com", "bob@example.com"],
          nums: [10, 20],
          codes: ["A1", "B2"],
          int_arr: [3, 4],
          matrix: [[{a: 1}, {b: 2}], [{c: 3}, {d: 4}]],
          pos_ints: [5, 6]
        )

        expect(created.emails).to eq(["Alice@Example.com", "bob@example.com"])
        expect(created.nums).to eq([10, 20])
        expect(created.codes).to eq(["A1", "B2"])
        expect(created.int_arr).to eq([3, 4])
        expect(created.matrix).to eq([[{"a" => 1}, {"b" => 2}], [{"c" => 3}, {"d" => 4}]])
        expect(created.pos_ints).to eq([5, 6])

        reloaded = items.find(1)
        expect(reloaded).to eq(created)
        expect(items.first).to eq(created)
        expect(items.pluck(:emails, :nums, :pos_ints)).to eq([
          [["Alice@Example.com", "bob@example.com"], [10, 20], [5, 6]]
        ])

        updated = items.update!(reloaded.with(nums: [30, 40], pos_ints: [7, 8]))
        expect(updated.nums).to eq([30, 40])
        expect(updated.pos_ints).to eq([7, 8])

        expect {
          adapter.transaction(requires_new: true) { items.create!(id: 0, emails: ["x@y.z"], nums: [1]) }
        }.to raise_error(ValueRecord::CheckViolation)
        expect {
          adapter.transaction(requires_new: true) { items.create!(id: 2, emails: ["x@y.z"], nums: [1, -5]) }
        }.to raise_error(ValueRecord::CheckViolation)
      end
    end

    it "does not mis-parse arrays of domains over arrays without a custom codec" do
      with_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE DOMAIN vr_int_arr AS integer[];
          CREATE TABLE vr_nested_arr_domains (
            id integer PRIMARY KEY,
            nested vr_int_arr[]
          );
        SQL

        model = build_model(adapter, :vr_nested_arr_domains)
        col = model.table_metadata.column!(:nested)
        expect(col.type_name).to eq("_vr_int_arr")
        expect { ValueRecord::Types.default_registry.for_column(col) }
          .to raise_error(ValueRecord::Types::UnknownTypeError, /_vr_int_arr/)
      end
    end
  end

  describe "custom domain codecs in Types::Registry" do
    it "prefers a registered domain codec over the base type while keeping regular columns and OID overrides intact" do
      with_adapter do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        conn.exec(<<~SQL)
          CREATE DOMAIN vr_pos_int AS integer CHECK (VALUE > 0);
          CREATE DOMAIN vr_email AS citext;
          CREATE TABLE vr_custom_domain_rows (
            id vr_pos_int PRIMARY KEY,
            plain_count integer NOT NULL,
            email vr_email NOT NULL,
            aliases vr_email[] NOT NULL
          );
        SQL

        email_codec = Class.new(ValueRecord::Types::TextCodec) do
          def cast(value, field: nil)
            result = super
            result&.downcase&.freeze
          end

          def deserialize(value, field: nil)
            result = super
            result&.downcase&.freeze
          end
        end.new(:vr_email)

        tagged_int = Class.new(ValueRecord::Types::IntegerCodec) do
          def deserialize(value, field: nil)
            val = super
            val.nil? ? nil : val * 10
          end
        end.new(:vr_pos_int, bits: 32)

        model = build_model(adapter, :vr_custom_domain_rows)
        model.type_registry = ValueRecord::Types.default_registry
          .register(codec: tagged_int, type_name: :vr_pos_int)
          .register(codec: email_codec, type_name: :vr_email)

        meta = model.table_metadata
        expect(model.type_registry.for_column(meta.column!(:id))).to equal(tagged_int)
        expect(model.type_registry.for_column(meta.column!(:plain_count))).to equal(ValueRecord::Types.default_registry.resolve!(:int4))
        expect(model.type_registry.for_column(meta.column!(:email))).to equal(email_codec)
        aliases_codec = model.type_registry.for_column(meta.column!(:aliases))
        expect(aliases_codec).to be_a(ValueRecord::Types::ArrayCodec)
        expect(aliases_codec.element_codec).to equal(email_codec)

        oid_only_codec = ValueRecord::Types::IntegerCodec.new(:custom_oid_int, bits: 32)
        oid_registry = ValueRecord::Types.default_registry.register(codec: oid_only_codec, type_name: :custom_oid_int, oid: 23)
        expect(oid_registry.for_column(meta.column!(:plain_count))).to equal(oid_only_codec)

        created = model.create!(
          id: 2,
          plain_count: 7,
          email: "Alice@Example.com",
          aliases: ["Bob@Example.com", "CAROL@EXAMPLE.COM"]
        )
        expect(created).to have_attributes(
          id: 20,
          plain_count: 7,
          email: "alice@example.com",
          aliases: ["bob@example.com", "carol@example.com"]
        )

        found = model.find(2)
        expect(found).to have_attributes(
          id: 20,
          plain_count: 7,
          email: "alice@example.com",
          aliases: ["bob@example.com", "carol@example.com"]
        )
        expect(model.where(email: "ALICE@EXAMPLE.COM").first.plain_count).to eq(7)
      end
    end

    it "handles schema-qualified domains safely without colliding with built-in type names and supports domains over unsupported base types" do
      with_adapter do |adapter, conn|
        conn.exec(<<~SQL)
          CREATE SCHEMA dom_ns;
          CREATE DOMAIN dom_ns.vr_tag AS integer;
          CREATE DOMAIN dom_ns.text AS integer;
          CREATE DOMAIN vr_point AS point;
          CREATE TABLE vr_qualified_domains (
            tag dom_ns.vr_tag,
            shadowed dom_ns.text,
            location vr_point
          );
        SQL

        introspector = ValueRecord::Schema::Introspector.new(adapter)
        table = introspector.inspect_table(:vr_qualified_domains)
        tag_col = table.column!(:tag)
        shadowed_col = table.column!(:shadowed)
        point_col = table.column!(:location)

        default_reg = ValueRecord::Types.default_registry
        expect(default_reg.for_column(tag_col)).to equal(default_reg.resolve!(:int4))
        expect(default_reg.for_column(shadowed_col)).to equal(default_reg.resolve!(:int4))
        expect { default_reg.for_column(point_col) }.to raise_error(ValueRecord::Types::UnknownTypeError)

        tag_codec = ValueRecord::Types::IntegerCodec.new(:vr_tag, bits: 32)
        shadow_codec = ValueRecord::Types::IntegerCodec.new(:dom_ns_text, bits: 32)
        point_codec = ValueRecord::Types::TextCodec.new(:vr_point)

        expect(default_reg.register(codec: tag_codec, type_name: "dom_ns.vr_tag").for_column(tag_col)).to equal(tag_codec)
        expect(default_reg.register(codec: tag_codec, type_name: :vr_tag).for_column(tag_col)).to equal(tag_codec)
        expect(default_reg.register(codec: shadow_codec, type_name: "dom_ns.text").for_column(shadowed_col)).to equal(shadow_codec)
        expect(default_reg.register(codec: point_codec, type_name: :vr_point).for_column(point_col)).to equal(point_codec)
      end
    end
  end
end
