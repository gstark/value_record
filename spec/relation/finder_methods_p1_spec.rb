# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation::FinderMethods do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  def model_for(type, values)
    @connection.exec("CREATE TEMP TABLE finder_items (id #{type} PRIMARY KEY)")
    @connection.exec("INSERT INTO finder_items VALUES #{values}")
    model = Class.new(ValueRecord::Record).extend(ValueRecord::Querying)
    model.table_name = "finder_items"
    model.adapter = @adapter
    model
  end

  let(:items) { model_for("bigint", "(1), (2)") }

  it "keeps the single ungrouped aggregate row over empty input" do
    id = items.arel_table[:id]
    empty = items.where(id: 999)
    [id.count, id.sum, id.maximum, id.minimum, id.average, id.count.as("total")].each do |expression|
      scope = empty.select(expression)
      expect(scope.to_a.size).to eq(1)
      expect(scope.exists?).to be(true)
      expect(scope.limit(0).exists?).to be(false)
      expect(scope.offset(1).exists?).to be(false)
    end
    expect(empty.select(id.count).having(id.count.gt(0)).exists?).to be(false)
  end

  %w[float4 float8 numeric].each do |type|
    it "matches and deduplicates NaN keys for #{type}" do
      model = model_for(type, "('NaN'), (1)")
      keys = [Float::NAN, BigDecimal("NaN")]
      keys.each { |key| expect(model.find([key]).first.id).to be_nan }
      capture = @adapter.capture_queries { model.find([*keys, 1, *keys]) }
      expect(capture.result.map(&:id)).to match([be_nan, eq(1)])
      expect(capture.application_events.first.bind_count).to eq(2)
    end
  end

  it "checks only the requested window before dropping missing keys" do
    expect { items.limit(1).find([999, 1]) }.to raise_error(ValueRecord::RecordNotFound, /found 0, expected 1/)
    expect(items.offset(1).limit(1).find([999, 1, 2]).map(&:id)).to eq([1])
    expect(items.order(:id).limit(1).find([999, 1]).map(&:id)).to eq([1])
  end

  %w[text varchar].each do |type|
    it "binds punctuation and SQL keywords as #{type} keys" do
      model = model_for(type, "('abc=='), ('foo--bar'), ('item(1)'), ('A AND B'), ('hello!'), ('active = true')")
      ["abc==", "foo--bar", "item(1)", "A AND B", "hello!", "active = true"].each do |key|
        capture = @adapter.capture_queries { model.exists?(key) }
        expect(capture.result).to be(true)
        expect(capture.application_events.first.bind_count).to eq(1)
      end
      expect(model.exists?("missing!")).to be(false)
    end
  end

  it "rejects predicates as primary keys before executing a lookup" do
    scope = items.where(id: 1)
    keys = [1..5, Range.new(nil, nil), items.where(id: 1), {id: 1}, items.arel_table.from.project(:id)]
    queries = @adapter.count_queries do
      [scope, items.all].each do |relation|
        keys.each { |key| expect { relation.find(key) }.to raise_error(ArgumentError, /scalar/) }
      end
    end
    expect(queries).to eq(0)
  end

  it "reports out-of-range bigint keys as missing without SQL" do
    items.table_metadata
    queries = @adapter.count_queries(include_schema: true) do
      [items.all, items.where(id: 1)].each do |scope|
        [10**30, -(10**30)].each do |id|
          expect { scope.find(id) }.to raise_error(ValueRecord::RecordNotFound) do |error|
            expect(error).to have_attributes(primary_key: :id, id: id)
          end
        end
      end
    end
    expect(queries).to eq(0)
  end

  it "checks the cast key against the codec before a direct lookup" do
    codec = Object.new
    def codec.cast(value) = Integer(value)
    def codec.serialize(value) = cast(value).to_s
    def codec.deserialize(value) = cast(value)
    def codec.unboundable?(value) = value == 2
    items.attribute_types = {id: codec}

    expect(items.find("1").id).to eq(1)
    queries = @adapter.count_queries(include_schema: true) do
      expect { items.find("2") }.to raise_error(ValueRecord::RecordNotFound)
    end
    expect(queries).to eq(0)
  end

  it "binds a compact text key with a numeric suffix on the first lookup" do
    expect(model_for("text", "('item=123')").exists?("item=123")).to be(true)
  end
end
