# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::ValueFreezer do
  let(:model) { Class.new(ValueRecord::Record) { fields :v } }

  it "copies every Struct member when each_pair is a field" do
    input = Struct.new(:each_pair, :value).new(+"one", [+"two"])
    copy = model.new(input).v
    input.each_pair.clear
    input.value.first.clear

    expect(copy.each_pair).to eq("one").and be_frozen
    expect(copy.value).to eq(["two"]).and be_frozen
    expect(copy.value.first).to be_frozen
  end

  it "returns a frozen Struct even when fields shadow freeze and copy methods" do
    box = Struct.new(:freeze, :dup, :members, :[], :[]=, :instance_variables, :instance_variable_get, :instance_variable_set)
    input = box.new(:omitted, +"two")
    extra = [+"three"]
    Kernel.instance_method(:instance_variable_set).bind_call(input, :@extra, extra)
    copy = described_class.freeze_copy(input)
    extra.first.clear

    expect(copy).to be_instance_of(box).and be_frozen
    expect(copy.freeze).to eq(:omitted)
    expect(copy.dup).to eq("two").and be_frozen
    saved = Kernel.instance_method(:instance_variable_get).bind_call(copy, :@extra)
    expect(saved).to eq(["three"]).and be_frozen
    expect(saved.first).to be_frozen
  end

  it "copies Data fields named to_h and with" do
    input = Data.define(:to_h, :with).new(+"one", [+"two"])
    copy = described_class.freeze_copy(input)
    input.to_h.clear
    input.with.first.clear

    expect(copy).to be_frozen
    expect(copy.to_h).to eq("one").and be_frozen
    expect(copy.with).to eq(["two"]).and be_frozen
    expect(copy.with.first).to be_frozen
  end

  it "uses the actual class for equality and hashing when a Struct has a class field" do
    box = Struct.new(:class)
    left = box.new("A")
    right = box.new("A")
    expect(ValueRecord::ValueEquality.eql?(left, right)).to be(true)
    expect(ValueRecord::ValueEquality.hash_value(left)).to eq(ValueRecord::ValueEquality.hash_value(right))
    record = model.new(left)
    expect(record).to eql(model.new(right))
    expect(record.with(v: right).v).to equal(record.v)
    expect(record.with(v: box.new("B"))).not_to eql(record)
    expect(ValueRecord::Projection.new(v: left)).to eql(ValueRecord::Projection.new(v: right))
  end

  it "isolates the internal message of an exception without instance variables" do
    message = +"one"
    error = RuntimeError.new(message)
    copy = described_class.freeze_copy(error)
    message.replace("two")

    expect(copy).to be_frozen
    expect(copy.message).to eq("one").and be_frozen
  end

  it "copies frozen custom exceptions with extra constructor arguments and a backtrace" do
    failure = Class.new(StandardError) do
      attr_reader :details

      def initialize(message, details)
        @details = details
        super(message)
      end
    end
    error = failure.new(+"message", [+"detail"])
    trace = [+"source:1"]
    error.set_backtrace(trace)
    copy = described_class.freeze_copy(error.freeze)
    trace.first.clear
    error.details.first.clear
    error.message.clear

    expect(copy).to be_instance_of(failure).and be_frozen
    expect(copy.message).to eq("message").and be_frozen
    expect(copy.details).to eq(["detail"]).and be_frozen
    expect(copy.details.first).to be_frozen
    expect(copy.backtrace).to eq(["source:1"]).and be_frozen
    expect(copy.backtrace.first).to be_frozen
  end

  it "copies unfrozen records in direct and nested attributes" do
    child = model.new(1).dup
    values = [+"one"]
    child.instance_variable_set(:@attributes, {v: values})
    direct = model.new(child).v
    nested = ValueRecord::Projection.new(v: [child]).v.first
    values.first.clear

    [direct, nested].each do |copy|
      expect(copy).not_to equal(child)
      expect(copy).to be_frozen
      expect(copy.v).to eq(["one"]).and be_frozen
      expect(copy.v.first).to be_frozen
    end
  end

  it "distinguishes signed Float and BigDecimal zeros in strict equality and hashing" do
    [[0.0, -0.0], [BigDecimal(0), BigDecimal("-0")]].each do |positive, negative|
      left = model.new([positive])
      right = model.new([negative])
      expect(left).to eq(right)
      expect(left).not_to eql(right)
      expect(left.hash).not_to eq(right.hash)
      expect(left).to eql(model.new([positive]))
      expect(right).to eql(model.new([negative]))
    end
  end

  it "persists float8 sign changes in both directions through snapshot updates" do
    TestSupport::TestDatabase.ensure_database!
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("CREATE TEMP TABLE signed_zeros (id serial PRIMARY KEY, v float8 NOT NULL)")
      klass = Class.new(ValueRecord::Record) { table_name :signed_zeros }
      klass.adapter = ValueRecord::Adapter.from_connection(connection)
      snapshot = klass.create!(v: 0.0)

      [-0.0, 0.0].each do |target|
        edited = snapshot.with(v: target)
        expect(edited.changes.keys).to eq([:v])
        expect(1.0 / edited.v).to eq(1.0 / target)
        snapshot = klass.update!(edited)
        expect(snapshot).not_to be_changed
        expect(1.0 / snapshot.v).to eq(1.0 / target)
        expect(1.0 / klass.find(snapshot.id).v).to eq(1.0 / target)
      end
    end
  end

  it "keeps equal Hash keys consistent with Ruby key lookup for signed zeros" do
    left = model.new({0.0 => "value"})
    right = model.new({-0.0 => "value"})
    expect(left).to eql(right)
    expect(left.hash).to eq(right.hash)
  end
end
