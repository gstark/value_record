# frozen_string_literal: true

require "spec_helper"
require "value_record"

RSpec.describe ValueRecord::ValueFreezer do
  let(:model) { Class.new(ValueRecord::Record) { fields :v } }

  it "copies a Data member named with without repeating initialization" do
    box = Data.define(:with) do
      def initialize(with:)
        super(with: with + [+"default"])
      end

      def label
        with.last
      end
    end
    input = box.new([+"first"])
    copy = model.new(input).v

    expect(copy).to be_instance_of(box).and be_frozen
    expect(copy.members).to eq([:with])
    expect(copy.to_h).to eq(with: ["first", "default"])
    expect(copy.label).to eq("default").and be_frozen
    expect(copy).to eq(input).and eql(input)
    expect(copy.hash).to eq(input.hash)
    input.with.first.clear
    expect(copy.with).to eq(["first", "default"]).and be_frozen
    expect(copy.with.first).to be_frozen
  end

  it "isolates extra Data state even when all members are immutable" do
    box = Class.new(Data.define(:id)) do
      attr_reader :notes

      def initialize(id:)
        @notes = []
        super
      end

      def to_h
        raise "custom to_h"
      end

      def with(**)
        raise "custom with"
      end
    end
    input = box.new(1)
    input.notes << +"saved"
    copy = ValueRecord::Projection.new(v: input).v
    input.notes.first.clear

    expect(copy).to be_instance_of(box).and be_frozen
    expect(copy.id).to eq(1)
    expect(copy.notes).to eq(["saved"]).and be_frozen
    expect(copy.notes.first).to be_frozen
  end

  it "preserves distinct equal elements in an identity Set before freezing it" do
    input = Set.new.compare_by_identity
    input << [+"one"] << [+"one"]
    def input.compare_by_identity?
      false
    end

    copy = model.new(input).v
    input.each { |item| item.first.clear }

    expect(copy).to be_compare_by_identity.and be_frozen
    expect(copy.size).to eq(2)
    expect(copy.include?(["one"])).to be(false)
    copy.each do |item|
      expect(item).to eq(["one"]).and be_frozen
      expect(item.first).to be_frozen
      expect(copy.include?(item)).to be(true)
    end
  end
end
