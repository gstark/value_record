# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PredicateBuilder handlers hardening" do
  before(:context) do
    TestSupport::TestDatabase.ensure_database!
  end

  def with_transaction_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK") unless connection.finished?
    end
  end

  describe ValueRecord::Relation::PredicateBuilder::ArrayHandler do
    def with_tagged_items_table
      with_transaction_adapter do |adapter, connection|
        adapter.execute(<<~SQL)
          CREATE TABLE predicate_p0_items (
            id bigserial PRIMARY KEY,
            tag text,
            tags text[]
          )
        SQL
        yield adapter, connection
      end
    end

    def build_item_model(adapter, &block)
      klass = Class.new(ValueRecord::Record)
      klass.table_name = "predicate_p0_items"
      klass.adapter = adapter
      klass.class_eval(&block) if block
      klass
    end

    def seed_items(adapter)
      adapter.execute(<<~SQL)
        INSERT INTO predicate_p0_items (id, tag, tags) VALUES
          (1, NULL, NULL),
          (2, 'vip', '{vip}'),
          (3, 'pro', '{pro}'),
          (4, 'free', '{free}')
      SQL
    end

    def build_cast_only_blank_to_nil
      Object.new.tap do |caster|
        def caster.cast(value)
          return nil if value.nil? || value == "" || value == :none

          value.to_s
        end
      end
    end

    def build_full_blank_to_nil_codec
      Object.new.tap do |codec|
        def codec.cast(value)
          return nil if value.nil? || value == "" || value == :none

          value.to_s
        end

        def codec.serialize(value)
          cast(value)
        end

        def codec.deserialize(value)
          value
        end
      end
    end

    def build_serialize_only_blank_to_nil_codec
      Object.new.tap do |codec|
        def codec.type_name = :text

        def codec.cast(value)
          return nil if value.nil?

          value.to_s
        end

        def codec.serialize(value)
          return nil if value.nil? || value == ""

          value.to_s
        end

        def codec.deserialize(value)
          value
        end
      end.freeze
    end

    it "splits cast-only nil-coerced elements out of IN and NOT IN predicates" do
      with_tagged_items_table do |adapter|
        seed_items(adapter)
        blank_to_nil = build_cast_only_blank_to_nil
        model = build_item_model(adapter) { attribute_types tag: blank_to_nil }

        single_match = model.where(tag: ["", "vip"])
        expect(single_match.to_sql).to end_with('("predicate_p0_items"."tag" = $1 OR "predicate_p0_items"."tag" IS NULL)')
        expect(single_match.compiled_query.binds).to eq(["vip"])
        expect(single_match.order(:id).pluck(:id)).to eq([1, 2])

        single_negated = model.where.not(tag: ["", "vip"])
        expect(single_negated.compiled_query.binds).to eq(["vip"])
        expect(single_negated.order(:id).pluck(:id)).to eq([3, 4])

        multi_match = model.where(tag: ["", "vip", "pro"])
        expect(multi_match.to_sql).to end_with('("predicate_p0_items"."tag" IN ($1, $2) OR "predicate_p0_items"."tag" IS NULL)')
        expect(multi_match.compiled_query.binds).to eq(["vip", "pro"])
        expect(multi_match.order(:id).pluck(:id)).to eq([1, 2, 3])

        multi_negated = model.where.not(tag: ["", "vip", "pro"])
        expect(multi_negated.compiled_query.binds).to eq(["vip", "pro"])
        expect(multi_negated.order(:id).pluck(:id)).to eq([4])

        only_blank = model.where(tag: [""])
        expect(only_blank.to_sql).to end_with('"predicate_p0_items"."tag" IS NULL')
        expect(only_blank.compiled_query.binds).to eq([])
        expect(only_blank.order(:id).pluck(:id)).to eq([1])

        not_only_blank = model.where.not(tag: [""])
        expect(not_only_blank.to_sql).to end_with('"predicate_p0_items"."tag" IS NOT NULL')
        expect(not_only_blank.compiled_query.binds).to eq([])
        expect(not_only_blank.order(:id).pluck(:id)).to eq([2, 3, 4])

        all_nil_coerced = model.where(tag: ["", :none, nil])
        expect(all_nil_coerced.to_sql).to end_with('"predicate_p0_items"."tag" IS NULL')
        expect(all_nil_coerced.order(:id).pluck(:id)).to eq([1])
      end
    end

    it "splits full serialize/deserialize nil-coerced elements out of IN and NOT IN predicates" do
      with_tagged_items_table do |adapter|
        seed_items(adapter)
        codec = build_full_blank_to_nil_codec
        model = build_item_model(adapter) { attribute_types tag: codec }

        single_match = model.where(tag: ["", "vip"])
        expect(single_match.to_sql).to end_with('("predicate_p0_items"."tag" = $1 OR "predicate_p0_items"."tag" IS NULL)')
        expect(single_match.compiled_query.binds).to eq(["vip"])
        expect(single_match.order(:id).pluck(:id)).to eq([1, 2])

        single_negated = model.where.not(tag: ["", "vip"])
        expect(single_negated.order(:id).pluck(:id)).to eq([3, 4])

        multi_match = model.where(tag: ["", "vip", "pro"])
        expect(multi_match.to_sql).to end_with('("predicate_p0_items"."tag" IN ($1, $2) OR "predicate_p0_items"."tag" IS NULL)')
        expect(multi_match.order(:id).pluck(:id)).to eq([1, 2, 3])
        expect(model.where.not(tag: ["", "vip", "pro"]).order(:id).pluck(:id)).to eq([4])

        only_blank = model.where(tag: [""])
        expect(only_blank.to_sql).to end_with('"predicate_p0_items"."tag" IS NULL')
        expect(only_blank.compiled_query.binds).to eq([])
        expect(only_blank.order(:id).pluck(:id)).to eq([1])

        not_only_blank = model.where.not(tag: [""])
        expect(not_only_blank.to_sql).to end_with('"predicate_p0_items"."tag" IS NOT NULL')
        expect(not_only_blank.compiled_query.binds).to eq([])
        expect(not_only_blank.order(:id).pluck(:id)).to eq([2, 3, 4])
      end
    end

    it "splits elements whose cast value is non-nil but value_for_database serializes to nil" do
      with_tagged_items_table do |adapter|
        seed_items(adapter)
        serialize_nil_codec = build_serialize_only_blank_to_nil_codec
        registry = ValueRecord::Types.default_registry.register(codec: serialize_nil_codec, type_name: "text", oid: 25)
        model = build_item_model(adapter)
        model.type_registry = registry

        match = model.where(tag: ["", "vip"])
        expect(match.to_sql).to end_with('("predicate_p0_items"."tag" = $1 OR "predicate_p0_items"."tag" IS NULL)')
        expect(match.compiled_query.binds).to eq(["vip"])
        expect(match.order(:id).pluck(:id)).to eq([1, 2])

        negated = model.where.not(tag: ["", "vip"])
        expect(negated.order(:id).pluck(:id)).to eq([3, 4])

        only_blank = model.where(tag: [""])
        expect(only_blank.to_sql).to end_with('"predicate_p0_items"."tag" IS NULL')
        expect(only_blank.order(:id).pluck(:id)).to eq([1])
        expect(model.where.not(tag: [""]).to_sql).to end_with('"predicate_p0_items"."tag" IS NOT NULL')
      end
    end

    it "preserves empty arrays, nested array CastError, array columns, and deduplicated NULL branches" do
      with_tagged_items_table do |adapter|
        seed_items(adapter)
        blank_to_nil = build_cast_only_blank_to_nil
        model = build_item_model(adapter) { attribute_types tag: blank_to_nil }

        mixed = model.where(tag: [nil, "", "vip"])
        expect(mixed.to_sql).to end_with('("predicate_p0_items"."tag" = $1 OR "predicate_p0_items"."tag" IS NULL)')
        expect(mixed.order(:id).pluck(:id)).to eq([1, 2])

        expect(model.where(tag: []).to_sql).to end_with("WHERE 1=0")
        expect(model.where.not(tag: []).to_sql).to end_with("WHERE 1=1")
        expect { model.where(tag: [["vip"]]) }.to raise_error(ValueRecord::Types::CastError)

        array_col = model.where(tags: ["vip"])
        expect(array_col.to_sql).to end_with('"predicate_p0_items"."tags" = $1')
        expect(array_col.order(:id).pluck(:id)).to eq([2])
      end
    end
  end

  describe ValueRecord::Relation::PredicateBuilder::RelationHandler do
    def with_subquery_tables
      with_transaction_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TABLE predicate_p0_users (
            id bigint PRIMARY KEY,
            active boolean NOT NULL,
            users_only_note text
          );
          CREATE TABLE predicate_p0_archived_users (
            archive_code bigint PRIMARY KEY,
            active boolean NOT NULL,
            archived_reason text
          );
          CREATE TABLE predicate_p0_orders (
            id bigserial PRIMARY KEY,
            user_id bigint NOT NULL
          );
          CREATE VIEW predicate_p0_active_authors AS
            SELECT id AS author_id FROM predicate_p0_users WHERE active;
          INSERT INTO predicate_p0_users (id, active, users_only_note) VALUES
            (10, true, 'u10'),
            (11, false, 'u11');
          INSERT INTO predicate_p0_archived_users (archive_code, active, archived_reason) VALUES
            (20, true, 'old'),
            (21, false, 'stale');
          INSERT INTO predicate_p0_orders (id, user_id) VALUES
            (1, 10),
            (2, 11),
            (3, 20),
            (4, 21);
        SQL
        yield adapter, connection
      end
    end

    def build_bound_model(adapter, table_name)
      klass = Class.new(ValueRecord::Record)
      klass.table_name = table_name
      klass.adapter = adapter
      klass
    end

    it "resolves subquery metadata from the subquery executor when the model has no class-level adapter" do
      with_subquery_tables do |adapter|
        orders = build_bound_model(adapter, "predicate_p0_orders")
        unbound_model = Class.new(ValueRecord::Record)
        users_table = ValueRecord::Arel::Table.new("predicate_p0_users")
        schema_cache = ValueRecord::Schema::Cache.for_adapter(adapter)
        custom_executor = ValueRecord::Relation::Executor.new(
          model: unbound_model,
          adapter:,
          schema_cache:
        )
        predicate_builder = ValueRecord::Relation::PredicateBuilder.new(
          users_table,
          schema_cache.fetch("predicate_p0_users")
        )
        subquery = ValueRecord::Relation.new(
          unbound_model,
          table: users_table,
          executor: custom_executor,
          predicate_builder:
        ).where(active: true)

        matched = orders.where(user_id: subquery)
        expect(matched.to_sql).to eq(
          'SELECT "predicate_p0_orders".* FROM "predicate_p0_orders" ' \
          'WHERE "predicate_p0_orders"."user_id" IN ' \
          '(SELECT "predicate_p0_users"."id" FROM "predicate_p0_users" WHERE "predicate_p0_users"."active" = $1)'
        )
        expect(matched.order(:id).pluck(:id)).to eq([1])
        expect(orders.where.not(user_id: subquery).order(:id).pluck(:id)).to eq([2, 3, 4])

        explicit = orders.where(user_id: subquery.select(:id))
        expect(explicit.order(:id).pluck(:id)).to eq([1])

        expect { orders.where(user_id: subquery.select(:missing_col)) }
          .to raise_error(ValueRecord::UnknownColumnError, /missing_col.*predicate_p0_users/)
      end
    end

    it "uses the subquery relation's own table metadata and primary key instead of the model's default table" do
      with_subquery_tables do |adapter|
        orders = build_bound_model(adapter, "predicate_p0_orders")
        users = build_bound_model(adapter, "predicate_p0_users")

        archived_table = ValueRecord::Arel::Table.new("predicate_p0_archived_users")
        schema_cache = ValueRecord::Schema::Cache.for_adapter(adapter)
        archived_executor = ValueRecord::Relation::Executor.new(
          model: users,
          adapter:,
          schema_cache:
        )
        archived_builder = ValueRecord::Relation::PredicateBuilder.new(
          archived_table,
          schema_cache.fetch("predicate_p0_archived_users")
        )
        archived_subquery = ValueRecord::Relation.new(
          users,
          table: archived_table,
          executor: archived_executor,
          predicate_builder: archived_builder
        ).where(active: true)

        implicit_pk = orders.where(user_id: archived_subquery)
        expect(implicit_pk.to_sql).to eq(
          'SELECT "predicate_p0_orders".* FROM "predicate_p0_orders" ' \
          'WHERE "predicate_p0_orders"."user_id" IN ' \
          '(SELECT "predicate_p0_archived_users"."archive_code" FROM "predicate_p0_archived_users" ' \
          'WHERE "predicate_p0_archived_users"."active" = $1)'
        )
        expect(implicit_pk.order(:id).pluck(:id)).to eq([3])

        wildcard = orders.where(user_id: archived_subquery.select(archived_table[ValueRecord::Arel.star]))
        expect(wildcard.to_sql).to include('SELECT "predicate_p0_archived_users"."archive_code"')
        expect(wildcard.order(:id).pluck(:id)).to eq([3])

        explicit_archived_col = orders.where(user_id: archived_subquery.select(:archive_code))
        expect(explicit_archived_col.order(:id).pluck(:id)).to eq([3])

        expect { orders.where(user_id: archived_subquery.select(:users_only_note)) }
          .to raise_error(ValueRecord::UnknownColumnError, /users_only_note.*predicate_p0_archived_users/)
      end
    end

    it "falls back to the model's schema_cache for the relation's table when no executor is attached" do
      with_subquery_tables do |adapter|
        orders = build_bound_model(adapter, "predicate_p0_orders")
        users = build_bound_model(adapter, "predicate_p0_users")
        archived_table = ValueRecord::Arel::Table.new("predicate_p0_archived_users")

        subquery = ValueRecord::Relation.new(users, table: archived_table, executor: nil)

        matched = orders.where(user_id: subquery)
        expect(matched.to_sql).to include('SELECT "predicate_p0_archived_users"."archive_code" FROM "predicate_p0_archived_users"')
        expect(matched.order(:id).pluck(:id)).to eq([3, 4])

        expect { orders.where(user_id: subquery.select(:users_only_note)) }
          .to raise_error(ValueRecord::UnknownColumnError, /users_only_note.*predicate_p0_archived_users/)
      end
    end

    it "honors an explicit primary_key override on the subquery relation's executor" do
      with_subquery_tables do |adapter|
        orders = build_bound_model(adapter, "predicate_p0_orders")
        unbound_model = Class.new(ValueRecord::Record)
        view_table = ValueRecord::Arel::Table.new("predicate_p0_active_authors")
        custom_executor = ValueRecord::Relation::Executor.new(
          model: unbound_model,
          adapter:,
          primary_key: :author_id
        )
        subquery = ValueRecord::Relation.new(unbound_model, table: view_table, executor: custom_executor)

        matched = orders.where(user_id: subquery)
        expect(matched.to_sql).to include('SELECT "predicate_p0_active_authors"."author_id" FROM "predicate_p0_active_authors"')
        expect(matched.order(:id).pluck(:id)).to eq([1])
      end
    end
  end
end
