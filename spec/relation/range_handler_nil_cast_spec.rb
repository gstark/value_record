# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Range endpoints cast to SQL NULL" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      connection.exec(<<~SQL)
        CREATE TABLE range_items (id integer PRIMARY KEY, code text, score float8);
        INSERT INTO range_items VALUES (1, NULL, NULL), (2, '0', '-Infinity'), (3, 'a', 1), (4, 'm', 2), (5, 'z', 'Infinity');
      SQL
      @model = Class.new(ValueRecord::Record)
      @model.table_name = "range_items"
      @model.adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    ensure
      connection.exec("ROLLBACK")
    end
  end

  let(:codec) do
    Class.new(ValueRecord::Types::TextCodec) do
      def cast(value, **)
        super unless value == ""
      end
    end.new(:text)
  end

  it "keeps a NULL lower bound below exclusive infinity", :aggregate_failures do
    zero_to_nil = Class.new(ValueRecord::Types::FloatCodec) do
      def cast(value, **)
        super unless value == 0
      end
    end.new(:float8)
    @model.attribute_types score: zero_to_nil
    relation = @model.where(score: 0...Float::INFINITY)
    expect(relation.to_sql).to end_with('"range_items"."score" >= $1 AND "range_items"."score" < $2')
    expect(relation.compiled_query.binds).to eq([nil, "Infinity"])
    expect(relation.pluck(:id)).to be_empty
  end

  [:attribute_types, :type_registry].each do |source|
    context "with a blank-to-NULL codec from #{source}" do
      before do
        if source == :attribute_types
          @model.attribute_types code: codec
        else
          @model.type_registry = ValueRecord::Types.default_registry.register(codec:, type_name: "text", oid: 25)
        end
      end

      [
        ["".."", [nil, nil], []],
        ["".."m", [nil, "m"], [5]],
        ["a".."", ["a", nil], [2]],
        [""..."m", [nil, "m"], [4, 5]],
        ["a"..."", ["a", nil], [2]]
      ].each do |range, binds, negated_ids|
        it "retains both bounds for reads and writes with #{range.inspect}" do
          relation = @model.where(code: range)
          comparison = range.exclude_end? ? '>= $1 AND "range_items"."code" < $2' : "BETWEEN $1 AND $2"
          expect(relation.to_sql).to end_with(%("range_items"."code" #{comparison}))
          expect(relation.compiled_query.binds).to eq(binds)
          expect(relation.pluck(:id)).to be_empty

          negated = @model.where.not(code: range)
          expect(negated.compiled_query.binds).to eq(binds)
          expect(negated.order(:id).pluck(:id)).to eq(negated_ids)
          expect(relation.update_all(code: "changed")).to eq(0)
          expect(relation.delete_all).to eq(0)
          expect(negated.update_all(score: 3)).to eq(negated_ids.size)
          expect(negated.delete_all).to eq(negated_ids.size)
          expect(@model.order(:id).pluck(:id)).to eq([1, 2, 3, 4, 5] - negated_ids)
        end
      end

      it "still uses IS NULL for scalar equality" do
        relation = @model.where(code: "")
        expect(relation.to_sql).to end_with('"range_items"."code" IS NULL')
        expect(relation.compiled_query.binds).to be_empty
        expect(relation.pluck(:id)).to eq([1])
      end
    end
  end

  it "keeps NULL binds in direct Arel range negation" do
    attribute = @model.arel_table[:code]
    bound = ValueRecord::Arel::Nodes::BindParam.new(ValueRecord::Arel::BindValue.new(value: nil, type: codec))
    [attribute.not_between(bound..bound), attribute.not_in(bound...bound)].each do |predicate|
      relation = @model.where(predicate)
      expect(relation.compiled_query.binds).to eq([nil, nil])
      expect(relation.pluck(:id)).to be_empty
    end
  end

  it "preserves unbounded Ruby ranges and equal non-NULL bounds" do
    @model.attribute_types code: codec
    [
      [nil..nil, "1=1", [], [1, 2, 3, 4, 5]],
      [.."m", '"range_items"."code" <= $1', ["m"], [2, 3, 4]],
      [nil..."m", '"range_items"."code" < $1', ["m"], [2, 3]],
      ["a".., '"range_items"."code" >= $1', ["a"], [3, 4, 5]],
      ["a"...nil, '"range_items"."code" >= $1', ["a"], [3, 4, 5]],
      ["a".."a", '"range_items"."code" = $1', ["a"], [3]]
    ].each do |range, sql, binds, ids|
      relation = @model.where(code: range)
      expect(relation.to_sql).to end_with("WHERE #{sql}")
      expect(relation.compiled_query.binds).to eq(binds)
      expect(relation.order(:id).pluck(:id)).to eq(ids)
    end
  end

  it "preserves inclusive and exclusive infinite ranges" do
    infinity = Float::INFINITY
    [
      [-infinity..infinity, '"range_items"."score" BETWEEN $1 AND $2', ["-Infinity", "Infinity"], [2, 3, 4, 5]],
      [-infinity...infinity, '"range_items"."score" < $1', ["Infinity"], [2, 3, 4]],
      [infinity.., '"range_items"."score" = $1', ["Infinity"], [5]],
      [..(-infinity), '"range_items"."score" = $1', ["-Infinity"], [2]]
    ].each do |range, sql, binds, ids|
      relation = @model.where(score: range)
      expect(relation.to_sql).to end_with("WHERE #{sql}")
      expect(relation.compiled_query.binds).to eq(binds)
      expect(relation.order(:id).pluck(:id)).to eq(ids)
    end
  end
end
