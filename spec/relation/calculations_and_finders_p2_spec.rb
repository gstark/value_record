# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/associations"
require "value_record/sql_expression"

RSpec.describe "Relation::Calculations, Executor, and FinderMethods P2 hardening" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      @connection.exec("BEGIN")
      example.run
    ensure
      @connection.exec("ROLLBACK")
    end
  end

  def build_model(table_name, class_name: nil, primary_key: :UNSET, &block)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Associations::Declarations
      extend ValueRecord::Querying

      define_singleton_method(:name) { class_name } if class_name
    end
    klass.table_name = table_name
    klass.primary_key = primary_key unless primary_key.equal?(:UNSET)
    klass.class_eval(&block) if block
    klass.adapter = @adapter
    klass
  end

  describe "Item 1: subquery-wrapped calculations with HAVING clauses" do
    it "remaps inner and joined table references in HAVING onto limited and distinct calculation subqueries" do
      @connection.exec(<<~SQL)
        CREATE TABLE calc_items (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          val INTEGER NOT NULL,
          bonus INTEGER NOT NULL
        )
      SQL
      @connection.exec(<<~SQL)
        CREATE TABLE calc_notes (
          id INTEGER PRIMARY KEY,
          calc_item_id INTEGER NOT NULL REFERENCES calc_items(id),
          weight INTEGER NOT NULL
        )
      SQL
      @connection.exec(<<~SQL)
        INSERT INTO calc_items (id, name, val, bonus) VALUES
          (1, 'alpha', 10, 2),
          (2, 'alpha', 10, 3),
          (3, 'beta', 30, 5)
      SQL
      @connection.exec(<<~SQL)
        INSERT INTO calc_notes (id, calc_item_id, weight) VALUES
          (10, 1, 7),
          (11, 2, 8),
          (12, 3, 9)
      SQL

      notes = stub_const("P2CalcNote", build_model(:calc_notes, class_name: "P2CalcNote"))
      items = stub_const("P2CalcItem", build_model(:calc_items, class_name: "P2CalcItem") do
        has_many :calc_notes, class_name: "P2CalcNote", foreign_key: :calc_item_id
      end)

      items_table = items.arel_table
      notes_table = notes.arel_table

      # Limited sum/count with Arel HAVING referencing inner table columns.
      expect(items.order(:id).limit(2).having(items_table[:val].sum.gt(0)).sum(:val)).to eq(20)
      expect(items.order(:id).limit(2).having(items_table[:val].sum.gt(100)).sum(:val)).to eq(0)
      expect(items.order(:id).limit(2).having(items_table[:bonus].sum.gteq(5)).sum(:val)).to eq(20)
      expect(items.order(:id).limit(2).having(items_table[:id].count.gt(0)).count).to eq(2)
      expect(items.order(:id).limit(2).having(items_table[:id].count.gt(5)).count).to eq(0)
      expect(items.order(:id).limit(2).having(items_table[:val].count.gt(0)).count(:val)).to eq(2)

      # Joined table references in HAVING on limited sum and count.
      expect(
        items.joins(:calc_notes).order(:id).limit(2).having(notes_table[:weight].sum.gteq(15)).sum(:val)
      ).to eq(20)
      expect(
        items.joins(:calc_notes).order(:id).limit(2).having(notes_table[:weight].sum.gt(100)).sum(:val)
      ).to eq(0)
      expect(
        items.joins(:calc_notes).order(:id).limit(2).having(notes_table[:calc_item_id].count.gteq(2)).count
      ).to eq(2)

      # Distinct subqueries with HAVING referencing projected columns.
      expect(items.distinct.limit(5).having(items_table[:val].sum.gt(0)).sum(:val)).to eq(40)
      expect(items.select(:name, :val).distinct.having(items_table[:name].count.gteq(2)).count).to eq(2)
      expect(items.distinct.limit(5).having(items_table[:id].count.gt(0)).count).to eq(3)

      # Table-qualified and unqualified SqlExpression in HAVING.
      expect(
        items.limit(5).having(ValueRecord::SqlExpression.new('SUM("calc_items"."val") > ?', 0)).sum(:val)
      ).to eq(50)
      expect(
        items.limit(5).having(ValueRecord::SqlExpression.new("SUM(calc_items.val) > 0")).count
      ).to eq(3)
      expect(
        items.limit(5).having(ValueRecord::SqlExpression.new("SUM(val) > 0")).sum(:val)
      ).to eq(50)
      expect(
        items.limit(5).having(ValueRecord::SqlExpression.new("SUM(val) > 0")).count
      ).to eq(3)

      # Distinct subquery cannot silently reference an unprojected inner column.
      expect {
        items.distinct.limit(5).having(items_table[:bonus].sum.gt(0)).sum(:val)
      }.to raise_error(ArgumentError, /HAVING/)
    end
  end

  describe "Item 2: pluck column alignment with Arel.star wildcards" do
    it "aligns attribute_types overrides accurately when pluck includes table[Arel.star]" do
      @connection.exec(<<~SQL)
        CREATE TABLE pluck_items (
          id INTEGER PRIMARY KEY,
          code TEXT NOT NULL,
          email TEXT NOT NULL
        )
      SQL
      @connection.exec(<<~SQL)
        CREATE TABLE pluck_extras (
          id INTEGER PRIMARY KEY,
          pluck_item_id INTEGER NOT NULL REFERENCES pluck_items(id),
          code TEXT NOT NULL
        )
      SQL
      @connection.exec("INSERT INTO pluck_items (id, code, email) VALUES (1, 'a1', 'SAM@EXAMPLE.COM')")
      @connection.exec("INSERT INTO pluck_extras (id, pluck_item_id, code) VALUES (10, 1, 'raw-extra')")

      code_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v
        def serialize(v, field: nil) = v
        def deserialize(v, field: nil) = v.nil? ? nil : "CODE:#{v}"
      end.new(:text)

      email_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v
        def serialize(v, field: nil) = v
        def deserialize(v, field: nil) = v.nil? ? nil : "MAIL:#{v.downcase}"
      end.new(:text)

      extras = stub_const("P2PluckExtra", build_model(:pluck_extras, class_name: "P2PluckExtra"))
      items = stub_const("P2PluckItem", build_model(:pluck_items, class_name: "P2PluckItem") do
        has_many :pluck_extras, class_name: "P2PluckExtra", foreign_key: :pluck_item_id
        attribute_types(code: code_codec, email: email_codec)
      end)

      table = items.arel_table
      extras_table = extras.arel_table
      star = ValueRecord::Arel.star

      expect(items.order(:id).pluck(table[star])).to eq([[1, "CODE:a1", "MAIL:sam@example.com"]])
      expect(items.order(:id).pluck(table[star], :email)).to eq([[1, "CODE:a1", "MAIL:sam@example.com", "MAIL:sam@example.com"]])
      expect(items.order(:id).pluck(:code, table[star])).to eq([["CODE:a1", 1, "CODE:a1", "MAIL:sam@example.com"]])
      expect(items.order(:id).pluck(:id, table[star], :email)).to eq([[1, 1, "CODE:a1", "MAIL:sam@example.com", "MAIL:sam@example.com"]])

      # Multi-wildcard join keeps model overrides scoped to the model table only.
      expect(
        items.joins(:pluck_extras).order(:id).pluck(table[star], extras_table[star], :email)
      ).to eq([[1, "CODE:a1", "MAIL:sam@example.com", 10, 1, "raw-extra", "MAIL:sam@example.com"]])
    end
  end

  describe "Item 3: bare CR terminating -- line comments in SQL alias and aggregate scanning" do
    it "strips aliases and detects aggregates after bare CR-terminated -- comments" do
      @connection.exec("CREATE TABLE cr_items (id INTEGER PRIMARY KEY, name TEXT)")
      @connection.exec("INSERT INTO cr_items (id, name) VALUES (1, 'a'), (2, 'b'), (3, NULL)")
      items = build_model(:cr_items, class_name: "P2CrItem")

      expect(items.select(ValueRecord::SqlExpression.new("name -- comment\r AS alias_name")).count).to eq(2)
      expect(items.select(ValueRecord::SqlExpression.new("name -- comment\rAS alias_name")).count).to eq(2)
      expect(items.select(ValueRecord::SqlExpression.new("name AS -- comment\r alias_name")).count).to eq(2)
      expect(items.select(ValueRecord::SqlExpression.new("-- comment\rCOUNT(*)")).count).to eq(1)
    end
  end

  describe "Item 4: PointTemplateCache object_id reuse safety" do
    it "never returns a stale cached template when model or explicit_attribute_types object_ids collide" do
      @connection.exec("CREATE TABLE pt_items (code TEXT PRIMARY KEY, label TEXT NOT NULL)")
      @connection.exec("INSERT INTO pt_items (code, label) VALUES ('ABC', 'upper'), ('PRE:abc', 'prefixed')")

      upcase_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v&.to_s&.upcase
        def serialize(v, field: nil) = v&.to_s&.upcase
        def deserialize(v, field: nil) = v
      end.new(:text)

      prefix_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v.nil? ? nil : "PRE:#{v}"
        def serialize(v, field: nil) = v.nil? ? nil : "PRE:#{v}"
        def deserialize(v, field: nil) = v
      end.new(:text)

      model_a = build_model(:pt_items, class_name: "P2PtA", primary_key: :code) do
        attribute_types(code: upcase_codec)
      end
      model_b = build_model(:pt_items, class_name: "P2PtB", primary_key: :code) do
        attribute_types(code: prefix_codec)
      end

      executor = ValueRecord::Relation::Executor.new(model: model_a, adapter: @adapter)
      rel_a = ValueRecord::Relation.new(model_a, executor:)
      rel_b = ValueRecord::Relation.new(model_b, executor:)

      # Force every lookup onto the same bucket to simulate recycled object_ids colliding.
      cache = executor.instance_variable_get(:@point_templates)
      allow(cache).to receive(:cache_key).and_return(:colliding_key)

      first_hit = rel_a.find("abc")
      expect(first_hit).to be_instance_of(model_a)
      expect(first_hit.label).to eq("upper")

      second_hit = rel_b.find("abc")
      expect(second_hit).to be_instance_of(model_b)
      expect(second_hit.label).to eq("prefixed")

      # Also verify same-model explicit_attribute_types replacement under a colliding key.
      expect(rel_a.find("abc").label).to eq("upper")
      model_a.attribute_types = {code: prefix_codec}

      reloaded_hit = rel_a.find("abc")
      expect(reloaded_hit).to be_instance_of(model_a)
      expect(reloaded_hit.label).to eq("prefixed")
    end

    it "does not strongly retain replaced explicit_attribute_types hashes in PointTemplateCache" do
      @connection.exec("CREATE TABLE pt_gc_items (code TEXT PRIMARY KEY)")
      @connection.exec("INSERT INTO pt_gc_items (code) VALUES ('A')")

      codec_one = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v&.to_s&.upcase
        def serialize(v, field: nil) = v&.to_s&.upcase
        def deserialize(v, field: nil) = v
      end.new(:text)

      model = build_model(:pt_gc_items, class_name: "P2PtGc", primary_key: :code)
      weak = ObjectSpace::WeakMap.new

      lambda do
        model.attribute_types = {code: codec_one}
        weak[:old_types] = model.explicit_attribute_types
        expect(model.find("a").code).to eq("A")
        model.attribute_types = {}
      end.call

      4.times { GC.start(full_mark: true, immediate_sweep: true) }
      expect(weak[:old_types]).to be_nil
    end
  end

  describe "Item 5: FinderMethods#first(0) short-circuit" do
    it "returns a frozen empty array with zero SQL and without requiring a primary key" do
      @connection.exec("CREATE TABLE first_zero_pk (id INTEGER PRIMARY KEY, label TEXT)")
      @connection.exec("INSERT INTO first_zero_pk (id, label) VALUES (1, 'one')")
      @connection.exec("CREATE TABLE first_zero_keyless (label TEXT)")
      @connection.exec("INSERT INTO first_zero_keyless (label) VALUES ('a')")

      keyed = build_model(:first_zero_pk, class_name: "P2FirstZeroKeyed")
      scoped = keyed.where(id: 1)
      cold_keyed = build_model(:first_zero_pk, class_name: "P2FirstZeroColdKeyed")
      keyless_explicit = build_model(:first_zero_keyless, class_name: "P2FirstZeroKeylessExplicit", primary_key: false)
      keyless_inferred = build_model(:first_zero_keyless, class_name: "P2FirstZeroKeylessInferred")

      queries = @adapter.count_queries(include_schema: true) do
        expect(cold_keyed.first(0)).to eq([]).and be_frozen
        expect(scoped.first(0)).to eq([]).and be_frozen
        expect(keyless_explicit.first(0)).to eq([]).and be_frozen
        expect(keyless_inferred.first(0)).to eq([]).and be_frozen
        expect { cold_keyed.first(-1) }.to raise_error(ArgumentError)
      end

      expect(queries).to eq(0)
    end
  end

  describe "Item 6: rejecting nil-casted primary keys in FinderMethods#find" do
    it "raises RecordNotFound instead of matching WHERE pk IS NULL across unscoped, scoped, and multi-ID find" do
      @connection.exec("CREATE TABLE nullable_pk_items (code TEXT, active BOOLEAN NOT NULL, label TEXT NOT NULL)")
      @connection.exec("INSERT INTO nullable_pk_items (code, active, label) VALUES (NULL, TRUE, 'null-row'), ('ABC', TRUE, 'real-row')")

      full_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil)
          str = v&.to_s&.strip
          (str.nil? || str.empty?) ? nil : str.upcase
        end

        def serialize(v, field: nil) = cast(v, field:)
        def deserialize(v, field: nil) = v
      end.new(:text)

      cast_only = Object.new
      def cast_only.cast(v)
        str = v&.to_s&.strip
        (str.nil? || str.empty?) ? nil : str.upcase
      end

      [full_codec, cast_only].each_with_index do |codec, idx|
        model = build_model(:nullable_pk_items, class_name: "P2NilPk#{idx}", primary_key: :code) do
          attribute_types(code: codec)
        end

        expect(model.find("abc").label).to eq("real-row")
        expect(model.where(active: true).find("abc").label).to eq("real-row")

        scoped = model.where(active: true)
        queries = @adapter.count_queries do
          expect { model.find("") }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.primary_key).to eq(:code)
            expect(error.id).to eq("")
          end
          expect { scoped.find("") }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error.primary_key).to eq(:code)
            expect(error.id).to eq("")
          end
          expect { model.find([""]) }.to raise_error(ValueRecord::RecordNotFound)
          expect { model.find(["abc", ""]) }.to raise_error(ValueRecord::RecordNotFound)
          expect { model.limit(1).find(["abc", ""]) }.to raise_error(ValueRecord::RecordNotFound)
        end
        expect(queries).to eq(0)
      end
    end
  end

  describe "Item 7: FinderMethods#exists?(false) on boolean primary keys" do
    it "queries boolean primary keys for exists?(false) while short-circuiting nil and non-boolean PKs with zero SQL" do
      @connection.exec("CREATE TABLE toggles (id BOOLEAN PRIMARY KEY, label TEXT NOT NULL)")
      @connection.exec("INSERT INTO toggles (id, label) VALUES (FALSE, 'off'), (TRUE, 'on')")
      @connection.exec("CREATE TABLE int_toggles (id INTEGER PRIMARY KEY)")
      @connection.exec("INSERT INTO int_toggles (id) VALUES (1)")

      toggles = build_model(:toggles, class_name: "P2Toggle")
      toggles.table_metadata

      capture = @adapter.capture_queries { toggles.exists?(false) }
      expect(capture.result).to be(true)
      expect(capture.application_events.size).to eq(1)
      expect(capture.application_events.first.sql).to eq('SELECT 1 AS one FROM "toggles" WHERE "toggles"."id" = $1 LIMIT 1')
      expect(capture.application_events.first.bind_count).to eq(1)

      expect(toggles.where(label: "off").exists?(false)).to be(true)
      expect(toggles.where(label: "on").exists?(false)).to be(false)

      @connection.exec("DELETE FROM toggles WHERE id = FALSE")
      expect(toggles.exists?(false)).to be(false)
      @connection.exec("INSERT INTO toggles (id, label) VALUES (FALSE, 'off')")

      # Cold model with explicit boolean PK codec on an uncached table also queries on exists?(false).
      @connection.exec("CREATE TABLE cold_bool_toggles (id BOOLEAN PRIMARY KEY)")
      @connection.exec("INSERT INTO cold_bool_toggles (id) VALUES (FALSE)")
      cold_typed_toggles = build_model(:cold_bool_toggles, class_name: "P2ColdTypedToggle") do
        attribute_types(id: ValueRecord::Types::BooleanCodec.new(:boolean))
      end
      expect(cold_typed_toggles.exists?(false)).to be(true)

      # nil, none, limit(0), and non-boolean PKs (both cold and warm) skip all SQL.
      cold_ints = build_model(:int_toggles, class_name: "P2ColdIntToggle")
      warm_ints = build_model(:int_toggles, class_name: "P2WarmIntToggle")
      warm_ints.table_metadata

      queries = @adapter.count_queries(include_schema: true) do
        expect(toggles.exists?(nil)).to be(false)
        expect(toggles.none.exists?(false)).to be(false)
        expect(toggles.limit(0).exists?(false)).to be(false)
        expect(cold_ints.exists?(false)).to be(false)
        expect(warm_ints.exists?(false)).to be(false)
      end
      expect(queries).to eq(0)
    end
  end
end
