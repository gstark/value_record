# frozen_string_literal: true

require "date"
require "spec_helper"
require "value_record"

RSpec.describe ValueRecord::ValueFreezer do
  it "deeply freezes the actual hash default and preserves shared references" do
    fallback = [+"saved"]
    input = Hash.new(fallback)
    input[:present] = fallback
    def input.default
      nil
    end

    copy = described_class.freeze_copy(input)
    fallback.first.clear
    expect(copy[:missing]).to eq(["saved"]).and be_frozen
    expect(copy.default).to equal(copy[:present])
    expect(copy.default.first).to be_frozen
  end

  it "preserves a shadowed hash default proc and calls it on the copy" do
    input = Hash.new { |hash, key| [hash.frozen?, key] }
    def input.default_proc
      nil
    end

    copy = described_class.freeze_copy(input)
    expect(copy[:missing]).to eq([true, :missing])
    expect(copy.default_proc).to be_frozen
    expect(Hash.instance_method(:default_proc).bind_call(input)).not_to be_frozen
  end

  it "isolates instance variables on frozen strings even with a hidden variable list" do
    input = +"value"
    notes = [+"saved"]
    input.instance_variable_set(:@notes, notes)
    def input.instance_variables
      []
    end
    input.freeze

    projection = ValueRecord::Projection.new(v: input, nested: [input])
    notes.first.clear
    [projection.v, projection.nested.first].each do |copy|
      expect(copy).to eq(input).and be_frozen
      saved = copy.instance_variable_get(:@notes)
      expect(saved).to eq(["saved"]).and be_frozen
      expect(saved.first).to be_frozen
    end
  end

  it "distinguishes identity and ordinary hashes in both directions" do
    identity = {}.compare_by_identity
    identity[[1]] = 1
    left = ValueRecord::Projection.new(h: identity)
    right = ValueRecord::Projection.new(h: {[1] => 1})

    expect(left).not_to eql(right)
    expect(right).not_to eql(left)
    expect(left).not_to eq(right)
    expect(right).not_to eq(left)
  end

  it "uses key identity and recursive value equality for identity hashes" do
    key = Object.new
    def key.hash
      raise "identity lookup must ignore key.hash"
    end
    key.freeze
    left = {}.compare_by_identity
    left[key] = [Float::NAN]
    left[:x] = 1
    right = {}.compare_by_identity
    right[:x] = 1
    right[key] = [Float::NAN]
    other = {}.compare_by_identity.merge!(:x => 1, key.dup => [Float::NAN])

    equality = ValueRecord::ValueEquality
    expect(equality.eql?(left, right)).to be(true)
    expect(equality.eql?(right, left)).to be(true)
    expect(equality.eql?(left, other)).to be(false)
    expect(equality.hash_value(left)).to eq(equality.hash_value(right))
  end

  it "preserves identity lookup when the hash shadows compare_by_identity?" do
    input = {}.compare_by_identity
    input[[1]] = 1
    input[[1]] = 2
    def input.compare_by_identity?
      false
    end

    copy = described_class.freeze_copy(input)
    expect(copy).to be_compare_by_identity
    expect(copy.size).to eq(2)
  end

  [Time.utc(2025, 1, 1), Date.new(2025, 1, 1)].each do |value|
    it "isolates instance variables on #{value.class} values" do
      input = value.dup
      notes = [+"saved"]
      input.instance_variable_set(:@notes, notes)
      copy = described_class.freeze_copy(input)
      notes.first.clear

      expect(copy).to eq(input).and be_frozen
      saved = copy.instance_variable_get(:@notes)
      expect(saved).to eq(["saved"]).and be_frozen
      expect(saved.first).to be_frozen
    end
  end

  it "rejects classes and modules even when the namespace itself is frozen" do
    model = Class.new(ValueRecord::Record) { fields :v }
    expect { described_class.freeze_copy(model) }.to raise_error(TypeError, /unsupported record value: Class/)
    expect { model.new([Module.new.freeze]) }.to raise_error(TypeError, /unsupported record value: Module/)
  end
end
