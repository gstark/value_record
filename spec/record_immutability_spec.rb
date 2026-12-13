# frozen_string_literal: true

require "bundler"
require "date"
require "open3"
require "spec_helper"
require "value_record/record"

RSpec.describe ValueRecord::Record, "immutability" do
  let(:model) do
    Class.new(described_class) do
      fields :payload
    end
  end

  it "copies mutable strings without freezing the caller's string" do
    name = +"Sam"
    record = model.new(payload: name)
    name.upcase!

    expect(record.payload).to eq("Sam").and be_frozen
  end

  it "copies nested arrays, ordered hashes, keys and values while freezing hash default procs" do
    key = [+"key"]
    names = [+"Sam"]
    entry = Hash.new { |hash, k| hash[k] = [] }
    entry[key] = names
    entry[:id] = 42
    input = [entry]
    record = model.new(input)

    key.first.upcase!
    key.clear
    names.first.upcase!
    names.clear
    entry.clear
    input.clear

    expect(record.payload).to eq([{["key"] => ["Sam"], :id => 42}]).and be_frozen
    copy = record.payload.first
    expect(copy).to be_frozen
    expect(copy.keys).to eq([["key"], :id])
    expect(copy.keys.first).to be_frozen
    expect(copy.keys.first.first).to be_frozen
    expect(copy.default_proc).to be_a(Proc).and be_frozen
    expect(copy.default_proc).not_to equal(entry.default_proc)
    expect { copy[:missing] }.to raise_error(FrozenError)
    expect(copy[["key"]]).to be_frozen
    expect(copy[["key"]].first).to be_frozen
  end

  it "protects mutable descendants of frozen arrays and hashes" do
    tags = [+"blue"]
    details = {tags: tags}
    input = [{details: details}.freeze].freeze
    record = model.new(input)

    tags.first.upcase!
    tags.clear
    details.clear

    copy = record.payload.first.fetch(:details)
    expect(copy).to eq(tags: ["blue"]).and be_frozen
    expect(copy[:tags]).to be_frozen
    expect(copy[:tags].first).to be_frozen
  end

  it "accepts only symbol keys in the attributes hash" do
    expect { ValueRecord::ValueFreezer.freeze_attributes("payload" => 1) }
      .to raise_error(ArgumentError, /Symbol/)
  end

  it "copies mutable times and both endpoints of an exclusive range" do
    time = Time.utc(2025)
    first = +"a"
    last = +"z"
    range = first...last
    saved_time, saved_range = model.new([time, range]).payload

    time.localtime("+05:00")
    first.upcase!
    last.upcase!

    expect(saved_time).to be_utc.and be_frozen
    expect(saved_range).to eq("a"..."z").and be_frozen
    expect(saved_range.begin).to be_frozen
    expect(saved_range.end).to be_frozen
  end

  it "copies set members before freezing the set" do
    member = [+"blue"]
    input = Set[member]
    record = model.new(input)
    member.first.upcase!
    member.clear
    input.clear

    expect(record.payload).to eq(Set[["blue"]]).and be_frozen
    expect(record.payload.first).to be_frozen
    expect(record.payload.first.first).to be_frozen
  end

  it "rebuilds Data only when a member needs a copy" do
    point = Data.define(:name, :tags)
    tags = [+"blue"]
    original = point.new("Sam", tags)
    immutable = point.new("Sam", :blue)
    copy, reused = model.new([original, immutable]).payload

    tags.first.upcase!
    tags.clear

    expect(copy).to eq(point.new("Sam", ["blue"])).and be_frozen
    expect(copy.tags).to be_frozen
    expect(copy.tags.first).to be_frozen
    expect(reused).to equal(immutable)
  end

  it "copies members of mutable and frozen structs" do
    box = Struct.new(:items)
    items = [+"blue"]
    mutable = box.new(items: items)
    frozen = box.new(items: items).freeze
    copies = model.new([mutable, frozen]).payload
    mutable.items = nil
    items.first.upcase!
    items.clear

    copies.each do |copy|
      expect(copy).to be_a(box).and be_frozen
      expect(copy.items).to eq(["blue"]).and be_frozen
      expect(copy.items.first).to be_frozen
    end
  end

  it "copies dates and custom values and reuses immutable values" do
    quantity = Class.new do
      attr_accessor :amount
    end
    input = quantity.new
    input.amount = 5
    date = Date.new(2025, 1, 1)
    immutable = [nil, true, false, 1, 2.5, :tag, 1r, 2i, "text", Time.utc(2025).freeze, quantity.new.freeze, model.new]
    saved_date, saved_input, saved_values = model.new([date, input, immutable]).payload
    input.amount = 10

    expect(date).not_to be_frozen
    expect(saved_date).to eq(date).and be_frozen
    expect(saved_input).to be_frozen
    expect(saved_input.amount).to eq(5)
    immutable.zip(saved_values).each { |original, saved| expect(saved).to equal(original) }
  end

  it "accepts BigDecimal when it is loaded outside the project bundle" do
    script = <<~RUBY
      decimal = BigDecimal("12.5")
      copy = ValueRecord::ValueFreezer.freeze_copy(decimal)
      abort "Invalid decimal copy" unless copy.frozen? && copy == decimal
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3(RbConfig.ruby, "-Ilib", "-rbigdecimal", "-rvalue_record/record", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "rejects runtime handles with an error that names the type" do
    handles = [$stdout, Mutex.new, Thread.current, Fiber.current, proc {}, method(:itself), Object.instance_method(:itself), binding]
    handles.each do |handle|
      expect { model.new(handle) }.to raise_error(TypeError, /#{handle.class}/)
    end
  end

  it "rejects direct and mutual cycles through elements, hash values and hash keys" do
    array = []
    array << array
    hash = {}
    hash[:self] = hash
    left = []
    right = [left]
    left << right
    keyed = {}
    keyed[[keyed]] = 1

    expect(ValueRecord::CyclicValueError).to be < ValueRecord::Error
    [array, hash, left, keyed].each do |value|
      expect { model.new(value) }.to raise_error(ValueRecord::CyclicValueError, /cyclic/i)
    end
  end

  it "rejects cycles through Struct, Data, Set and Range members" do
    items = []
    box = Struct.new(:items).new(items)
    items << box
    children = []
    node = Data.define(:children).new(children)
    children << node
    set = Set.new
    set.add(set)
    endpoint = []
    range = Range.new(endpoint, nil)
    endpoint << range

    [box, node, set, range].each do |value|
      expect { model.new(value) }.to raise_error(ValueRecord::CyclicValueError)
    end
  end

  it "allows separate branches to share a mutable leaf" do
    leaf = [+"v"]
    record = model.new([leaf, leaf])
    leaf.first.upcase!
    leaf.clear

    expect(record.payload).to eq([["v"], ["v"]])
    record.payload.each do |copy|
      expect(copy).to be_frozen
      expect(copy.first).to be_frozen
    end
  end

  it "exposes no writable references through readers, hashes or pattern matching" do
    record = model.new([{tags: [+"blue"]}])
    hashes = [record.to_h, record.deconstruct_keys(nil), record.deconstruct_keys([:payload])]
    hashes.each { |hash| expect { hash[:payload] = nil }.to raise_error(FrozenError) }
    expect { record.deconstruct << nil }.to raise_error(FrozenError)

    values = hashes.map { |hash| hash.fetch(:payload) }
    values.push(record.payload, record.deconstruct.first)
    values.each do |value|
      expect { value << nil }.to raise_error(FrozenError)
      expect { value.first[:tags] = nil }.to raise_error(FrozenError)
      expect { value.first[:tags] << nil }.to raise_error(FrozenError)
      expect { value.first[:tags].first.upcase! }.to raise_error(FrozenError)
    end
  end

  it "protects transformed hash keys and values without freezing block inputs" do
    key = [+"label"]
    extra = [+"new"]
    result = model.new(1).to_h { |_, value| [key, [value, extra]] }
    key.clear
    extra.clear

    expect(result).to eq({["label"] => [1, ["new"]]}).and be_frozen
    expect(result.keys.first).to be_frozen
    expect(result.fetch(["label"]).last).to be_frozen
  end

  it "shares the initial snapshot's frozen attributes and preserves distinct histories across copies" do
    initial = {"payload" => {tags: [+"first"]}}
    original = model.send(:instantiate_snapshot, initial)
    baseline = original.instance_variable_get(:@baseline)
    expect(baseline).to equal(original.to_h)

    changes = {payload: {tags: [+"second"]}}
    edited = model.send(:instantiate_snapshot, changes, baseline: baseline)
    history = {"payload" => {tags: [+"other"]}}
    revised = model.send(:instantiate_snapshot, edited.to_h, baseline: history)

    [initial, changes, history].each do |input|
      tags = input.values.first.fetch(:tags)
      tags.first.upcase!
      tags.clear
      input.clear
    end

    expect(original.payload).to eq(tags: ["first"])
    expect(edited.payload).to eq(tags: ["second"])
    expect(revised).to eq(edited)
    [[original, "first"], [edited, "first"], [revised, "other"]].each do |record, expected|
      saved = record.instance_variable_get(:@baseline)
      expect(saved).to eq(payload: {tags: [expected]}).and be_frozen
      expect(saved[:payload]).to be_frozen
      expect(saved[:payload][:tags]).to be_frozen
      expect(saved[:payload][:tags].first).to be_frozen
    end
  end

  it "rejects cycles in snapshot attributes and explicit baselines" do
    attributes = {payload: []}
    attributes[:payload] << attributes

    expect { model.send(:instantiate_snapshot, attributes) }.to raise_error(ValueRecord::CyclicValueError)
    expect { model.send(:instantiate_snapshot, {payload: nil}, baseline: attributes) }
      .to raise_error(ValueRecord::CyclicValueError)
  end
end
