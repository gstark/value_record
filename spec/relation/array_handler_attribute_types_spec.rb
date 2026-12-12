# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PredicateBuilder::ArrayHandler with custom attribute_types" do
  before(:context) do
    TestSupport::TestDatabase.ensure_database!
  end

  def with_transaction_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("BEGIN")
      adapter.execute(<<~SQL)
        CREATE TABLE array_handler_attr_types_items (
          id bigserial PRIMARY KEY,
          tags text[],
          name text
        )
      SQL
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK") unless connection.finished?
    end
  end

  def build_model(adapter, &block)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = "array_handler_attr_types_items"
    klass.adapter = adapter
    klass.class_eval(&block) if block
    klass
  end

  def build_cast_only_tag_normalizer
    Object.new.tap do |caster|
      def caster.cast(value)
        return nil if value.nil?
        raise ValueRecord::Types::CastError.new(type_name: :_text) unless value.is_a?(Array)

        value.map { |item| item.is_a?(Array) ? cast(item) : item&.to_s&.downcase }
      end
    end
  end

  def build_full_tag_codec
    base = ValueRecord::Types.default_registry.resolve!(:_text)
    Object.new.tap do |codec|
      codec.define_singleton_method(:cast) do |value|
        return nil if value.nil?
        raise ValueRecord::Types::CastError.new(type_name: :_text) unless value.is_a?(Array)

        value.map { |item| item.is_a?(Array) ? cast(item) : item&.to_s&.upcase }
      end

      codec.define_singleton_method(:serialize) do |value|
        return nil if value.nil?

        base.serialize(cast(value))
      end

      codec.define_singleton_method(:deserialize) do |value|
        return nil if value.nil?

        base.deserialize(value)
      end
    end
  end

  describe "cast-only attribute_types override on a text[] column" do
    it "binds empty array predicates with equality and inequality instead of 1=0 or 1=1" do
      with_transaction_adapter do |adapter|
        caster = build_cast_only_tag_normalizer
        model = build_model(adapter) { attribute_types tags: caster }

        empty_row = model.create!(tags: [], name: "empty")
        ab_row = model.create!(tags: ["A", "B"], name: "ab")
        model.create!(tags: nil, name: "missing")

        eq_empty = model.where(tags: [])
        expect(eq_empty.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(eq_empty.to_sql).not_to include("1=0")
        expect(eq_empty.compiled_query.binds).to eq(["{}"])
        expect(eq_empty.order(:id).pluck(:id)).to eq([empty_row.id])

        not_empty = model.where.not(tags: [])
        expect(not_empty.to_sql).to end_with('"array_handler_attr_types_items"."tags" != $1')
        expect(not_empty.to_sql).not_to include("1=1")
        expect(not_empty.compiled_query.binds).to eq(["{}"])
        expect(not_empty.order(:id).pluck(:id)).to eq([ab_row.id])
      end
    end

    it "binds non-empty array predicates with equality and runs the custom caster instead of IN" do
      with_transaction_adapter do |adapter|
        caster = build_cast_only_tag_normalizer
        model = build_model(adapter) { attribute_types tags: caster }

        ab_row = model.create!(tags: ["a", "b"], name: "ab")
        model.create!(tags: ["b", "a"], name: "ba")
        model.create!(tags: [], name: "empty")

        relation = model.where(tags: ["A", "B"])
        expect(relation.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(relation.to_sql).not_to include(" IN ")
        expect(relation.compiled_query.binds).to eq(["{a,b}"])
        expect(relation.pluck(:id)).to eq([ab_row.id])
      end
    end

    it "handles nested arrays on a text[] column without NoMethodError" do
      with_transaction_adapter do |adapter|
        caster = build_cast_only_tag_normalizer
        model = build_model(adapter) { attribute_types tags: caster }

        nested_row = model.create!(tags: [["A"]], name: "nested")
        model.create!(tags: ["a"], name: "flat")

        relation = model.where(tags: [["A"]])
        expect(relation.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(relation.compiled_query.binds).to eq(["{{a}}"])
        expect(relation.pluck(:id)).to eq([nested_row.id])
      end
    end
  end

  describe "full serialize/deserialize attribute_types override on a text[] column" do
    it "binds empty array predicates with equality and inequality instead of 1=0 or 1=1" do
      with_transaction_adapter do |adapter|
        codec = build_full_tag_codec
        model = build_model(adapter) { attribute_types tags: codec }

        empty_row = model.create!(tags: [], name: "empty")
        ab_row = model.create!(tags: ["a", "b"], name: "ab")
        model.create!(tags: nil, name: "missing")

        eq_empty = model.where(tags: [])
        expect(eq_empty.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(eq_empty.to_sql).not_to include("1=0")
        expect(eq_empty.compiled_query.binds).to eq(["{}"])
        expect(eq_empty.order(:id).pluck(:id)).to eq([empty_row.id])

        not_empty = model.where.not(tags: [])
        expect(not_empty.to_sql).to end_with('"array_handler_attr_types_items"."tags" != $1')
        expect(not_empty.to_sql).not_to include("1=1")
        expect(not_empty.compiled_query.binds).to eq(["{}"])
        expect(not_empty.order(:id).pluck(:id)).to eq([ab_row.id])
      end
    end

    it "binds non-empty and nested array predicates with equality and runs custom serialization" do
      with_transaction_adapter do |adapter|
        codec = build_full_tag_codec
        model = build_model(adapter) { attribute_types tags: codec }

        ab_row = model.create!(tags: ["a", "b"], name: "ab")
        nested_row = model.create!(tags: [["a"]], name: "nested")
        model.create!(tags: ["b", "a"], name: "ba")
        model.create!(tags: [], name: "empty")

        relation = model.where(tags: ["a", "b"])
        expect(relation.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(relation.to_sql).not_to include(" IN ")
        expect(relation.compiled_query.binds).to eq(["{A,B}"])
        expect(relation.pluck(:id)).to eq([ab_row.id])

        nested_relation = model.where(tags: [["a"]])
        expect(nested_relation.to_sql).to end_with('"array_handler_attr_types_items"."tags" = $1')
        expect(nested_relation.compiled_query.binds).to eq(["{{A}}"])
        expect(nested_relation.pluck(:id)).to eq([nested_row.id])
      end
    end
  end

  describe "custom attribute_types override without #type_name on a scalar column" do
    it "raises Types::CastError instead of NoMethodError for nested arrays on a cast-only override" do
      with_transaction_adapter do |adapter|
        caster = Object.new
        def caster.cast(value) = value&.to_s&.strip
        model = build_model(adapter) { attribute_types name: caster }

        expect { model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:text)
          expect(error.field).to eq(:name)
        end
      end
    end

    it "raises Types::CastError instead of NoMethodError for nested arrays on a full serialize/deserialize override" do
      with_transaction_adapter do |adapter|
        codec = Object.new
        def codec.cast(value) = value&.to_s&.strip
        def codec.serialize(value) = value&.to_s&.strip
        def codec.deserialize(value) = value&.to_s
        model = build_model(adapter) { attribute_types name: codec }

        expect { model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:text)
          expect(error.field).to eq(:name)
        end
      end
    end

    it "uses custom #type_name when present and falls back to :unknown when no codec defines #type_name" do
      with_transaction_adapter do |adapter|
        named_caster = Object.new
        def named_caster.type_name = :custom_label
        def named_caster.cast(value) = value&.to_s
        named_cast_model = build_model(adapter) { attribute_types name: named_caster }

        expect { named_cast_model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:custom_label)
          expect(error.field).to eq(:name)
        end

        named_full = Object.new
        def named_full.type_name = :custom_full_label
        def named_full.cast(value) = value&.to_s
        def named_full.serialize(value) = value&.to_s
        def named_full.deserialize(value) = value&.to_s
        named_full_model = build_model(adapter) { attribute_types name: named_full }

        expect { named_full_model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:custom_full_label)
          expect(error.field).to eq(:name)
        end

        nameless_codec = Object.new
        def nameless_codec.cast(value) = value&.to_s
        def nameless_codec.serialize(value) = value&.to_s
        nameless_registry = Object.new
        nameless_registry.define_singleton_method(:for_column) { |_column| nameless_codec }
        nameless_registry.define_singleton_method(:resolve!) { |**| nameless_codec }

        nameless_model = build_model(adapter)
        nameless_model.type_registry = nameless_registry

        expect { nameless_model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:unknown)
          expect(error.field).to eq(:name)
        end

        nameless_override_model = build_model(adapter) { attribute_types name: nameless_codec }
        nameless_override_model.type_registry = nameless_registry

        expect { nameless_override_model.where(name: [["nested"]]) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.type_name).to eq(:unknown)
          expect(error.field).to eq(:name)
        end
      end
    end
  end
end
