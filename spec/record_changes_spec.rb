# frozen_string_literal: true

require "spec_helper"
require "value_record/record"

RSpec.describe ValueRecord::Record, "with, changes, and changed?" do
  def build_user_class(&block)
    Class.new(ValueRecord::Record) do
      fields :id, :first_name, :last_name, :email, :active
      class_eval(&block) if block
    end
  end

  def snapshot(model, attributes)
    model.send(:instantiate_snapshot, attributes)
  end

  describe "single-field edits" do
    it "returns self for no-arg with and tracks a single-field change without mutating the original" do
      user_class = build_user_class
      user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      expect(user.with).to equal(user)

      renamed = user.with(first_name: "Samuel")

      expect(renamed).to be_frozen
      expect(renamed).not_to equal(user)
      expect(user.first_name).to eq("Sam")
      expect(user.changes).to eq({}).and be_frozen
      expect(user.changed?).to be(false)
      expect(user.changed?(:first_name)).to be(false)

      expect(renamed.first_name).to eq("Samuel")
      expect(renamed.last_name).to eq("Rivera")
      expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"]}).and be_frozen
      expect(renamed.changes[:first_name]).to be_frozen
      expect(renamed.changed?).to be(true)
      expect(renamed.changed?(:first_name)).to be(true)
      expect(renamed.changed?("first_name")).to be(true)
      expect(renamed.changed?(:last_name)).to be(false)
    end
  end

  describe "chained edits and round-trip reverts" do
    it "tracks net changes against the original persisted baseline across chained edits" do
      user_class = build_user_class
      user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      first_edit = user.with(first_name: "Samuel")
      second_edit = first_edit.with(first_name: "Sammy")

      expect(second_edit.first_name).to eq("Sammy")
      expect(second_edit.changes).to eq({first_name: ["Sam", "Sammy"]}).and be_frozen
      expect(second_edit.changed?).to be(true)
      expect(first_edit.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect(second_edit.instance_variable_get(:@__vr_baseline))
        .to equal(user.instance_variable_get(:@__vr_baseline))
    end

    it "drops a field from changes and clears changed? when reverted to the baseline value" do
      user_class = build_user_class
      user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      reverted = user.with(first_name: "Samuel").with(first_name: "Sam")

      expect(reverted.first_name).to eq("Sam")
      expect(reverted.changes).to eq({}).and be_frozen
      expect(reverted.changed?).to be(false)
      expect(reverted.changed?(:first_name)).to be(false)
      expect(reverted).to eq(user)
    end
  end

  describe "falsy, empty, nil, and numeric boundary changes" do
    it "detects nil, false, empty string, and numeric type transitions accurately" do
      user_class = build_user_class
      nil_user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: nil, active: nil)
      false_user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "", active: false)

      nil_to_false = nil_user.with(active: false)
      expect(nil_to_false.changes).to eq({active: [nil, false]})
      expect(nil_to_false.changed?).to be(true)
      expect(nil_to_false.with(active: nil).changes).to eq({})
      expect(nil_to_false.with(active: nil).changed?).to be(false)

      false_to_nil = false_user.with(active: nil)
      expect(false_to_nil.changes).to eq({active: [false, nil]})
      expect(false_to_nil.changed?).to be(true)

      nil_to_empty = nil_user.with(email: "")
      expect(nil_to_empty.changes).to eq({email: [nil, ""]})

      empty_to_nil = false_user.with(email: nil)
      expect(empty_to_nil.changes).to eq({email: ["", nil]})

      false_to_true = false_user.with(active: true)
      expect(false_to_true.changes).to eq({active: [false, true]})

      metric_class = Class.new(ValueRecord::Record) { fields :id, :score }
      metric = snapshot(metric_class, id: 1, score: 0)
      float_metric = metric.with(score: 0.0)
      expect(float_metric.changes).to eq({score: [0, 0.0]})
      expect(float_metric.changed?).to be(true)
    end
  end

  describe "multi-attribute edits and independent branches" do
    it "keeps only net-changed attributes after a partial revert" do
      user_class = build_user_class
      user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      edited = user.with(first_name: "Samuel", last_name: "Ng", active: false)
      partial = edited.with(first_name: "Sam")

      expect(edited.changes).to eq(
        {
          first_name: ["Sam", "Samuel"],
          last_name: ["Rivera", "Ng"],
          active: [true, false]
        }
      )
      expect(partial.changes).to eq(
        {
          last_name: ["Rivera", "Ng"],
          active: [true, false]
        }
      )
      expect(partial.changed?(:first_name)).to be(false)
      expect(partial.changed?(:last_name)).to be(true)
      expect(partial.changed?(:active)).to be(true)
    end

    it "isolates independent branches created from one shared persisted source" do
      user_class = build_user_class
      user = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      branch_a = user.with(first_name: "Avery")
      branch_b = user.with(last_name: "Chen")

      expect(branch_a.first_name).to eq("Avery")
      expect(branch_a.last_name).to eq("Rivera")
      expect(branch_a.changes).to eq({first_name: ["Sam", "Avery"]})

      expect(branch_b.first_name).to eq("Sam")
      expect(branch_b.last_name).to eq("Chen")
      expect(branch_b.changes).to eq({last_name: ["Rivera", "Chen"]})

      expect(user.changes).to eq({})
      expect(branch_a.instance_variable_get(:@__vr_baseline))
        .to equal(user.instance_variable_get(:@__vr_baseline))
      expect(branch_b.instance_variable_get(:@__vr_baseline))
        .to equal(user.instance_variable_get(:@__vr_baseline))
    end
  end

  describe "subclass preservation and value semantics" do
    it "preserves subclass identity, domain methods, and excludes change history from equality, hashing, and inspect" do
      user_class = build_user_class do
        def full_name
          "#{first_name} #{last_name}"
        end
      end
      stub_const("User", user_class)

      user = snapshot(User, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)
      renamed = user.with(first_name: "Samuel")
      fresh_samuel = snapshot(User, id: 42, first_name: "Samuel", last_name: "Rivera", email: "sam@example.com", active: true)

      expect(renamed.instance_of?(User)).to be(true)
      expect(renamed.full_name).to eq("Samuel Rivera")
      expect(renamed == fresh_samuel).to be(true)
      expect(renamed.eql?(fresh_samuel)).to be(true)
      expect(renamed.hash).to eq(fresh_samuel.hash)
      expect({renamed => :ok}[fresh_samuel]).to eq(:ok)
      expect(renamed.to_h).to eq(fresh_samuel.to_h)
      expect(renamed.deconstruct).to eq(fresh_samuel.deconstruct)
      expect(renamed.deconstruct_keys(%i[first_name])).to eq({first_name: "Samuel"})
      expect(renamed.inspect).to eq(fresh_samuel.inspect)
      expect(renamed.inspect).not_to include("changes")
      expect(renamed.inspect).not_to include("baseline")
    end
  end

  describe "attribute validation" do
    it "rejects unknown attributes in with and changed?, rejects duplicate string/symbol keys, and respects snapshot members" do
      user_class = Class.new(ValueRecord::Record)
      user_class.bind_schema(%i[id first_name last_name])
      old_snapshot = snapshot(user_class, id: 42, first_name: "Sam", last_name: "Rivera")

      user_class.bind_schema(%i[id first_name nickname])
      new_snapshot = snapshot(user_class, id: 42, first_name: "Sam", nickname: "Sammy")

      expect { old_snapshot.with(role: "admin") }.to raise_error(ArgumentError, /unknown attribute.*role/)
      expect { old_snapshot.with(nickname: "Sammy") }.to raise_error(ArgumentError, /unknown attribute.*nickname/)
      expect { new_snapshot.with(last_name: "Ng") }.to raise_error(ArgumentError, /unknown attribute.*last_name/)
      expect { old_snapshot.changed?(:role) }.to raise_error(ArgumentError, /unknown attribute.*role/)
      expect { old_snapshot.with(:first_name => "A", "first_name" => "B") }
        .to raise_error(ArgumentError, /duplicate attribute.*first_name/)

      by_string_key = old_snapshot.with("first_name" => "Samuel")
      expect(by_string_key.first_name).to eq("Samuel")
      expect(by_string_key.changes).to eq({first_name: ["Sam", "Samuel"]})
    end
  end

  describe "primary key configuration and immutability" do
    it "defaults to :id, inherits cleanly across subclasses, supports keyless models and bind_schema, and validates names" do
      base_class = Class.new(ValueRecord::Record)
      uuid_base = Class.new(ValueRecord::Record) do
        primary_key :uuid
      end
      uuid_child = Class.new(uuid_base)
      overridden_child = Class.new(uuid_base) do
        self.primary_key = "code"
      end
      keyless_false = Class.new(ValueRecord::Record) do
        primary_key false
      end
      keyless_nil = Class.new(ValueRecord::Record) do
        primary_key nil
      end
      bound_class = Class.new(ValueRecord::Record)

      expect(ValueRecord::Record.primary_key).to eq(:id)
      expect(base_class.primary_key).to eq(:id)
      expect(uuid_base.primary_key).to eq(:uuid)
      expect(uuid_child.primary_key).to eq(:uuid)
      expect(overridden_child.primary_key).to eq(:code)
      expect(keyless_false.primary_key).to be_nil
      expect(keyless_nil.primary_key).to be_nil

      bound_class.bind_schema(%i[uuid name], primary_key: :uuid)
      expect(bound_class.primary_key).to eq(:uuid)
      bound_class.bind_schema(%i[uuid name])
      expect(bound_class.primary_key).to eq(:uuid)
      bound_class.bind_schema(%i[uuid name], primary_key: nil)
      expect(bound_class.primary_key).to be_nil

      expect { base_class.primary_key = 123 }.to raise_error(ArgumentError)
      expect { base_class.primary_key = true }.to raise_error(ArgumentError)
      expect { base_class.primary_key = "bad name" }.to raise_error(ArgumentError)
    end

    it "prevents changing the primary key on persisted records while allowing unchanged values, keyless models, and unsaved records" do
      expect(ValueRecord::ImmutablePrimaryKeyError).to be < ValueRecord::Error

      user_class = build_user_class
      stub_const("User", user_class)
      user = snapshot(User, id: 42, first_name: "Sam", last_name: "Rivera", email: "sam@example.com", active: true)

      expect { user.with(id: 99) }
        .to raise_error(ValueRecord::ImmutablePrimaryKeyError, /:id.*User/)
      expect { user.with(id: nil) }
        .to raise_error(ValueRecord::ImmutablePrimaryKeyError, /:id.*User/)

      same_pk = user.with(id: 42)
      expect(same_pk.id).to eq(42)
      expect(same_pk.changes).to eq({})
      expect(same_pk.changed?).to be(false)

      same_pk_with_edit = user.with(id: 42, first_name: "Samuel")
      expect(same_pk_with_edit.changes).to eq({first_name: ["Sam", "Samuel"]})

      item_class = Class.new(ValueRecord::Record) do
        primary_key :uuid
        fields :uuid, :id, :name
      end
      item = snapshot(item_class, uuid: "abc", id: 1, name: "Widget")
      expect { item.with(uuid: "xyz") }.to raise_error(ValueRecord::ImmutablePrimaryKeyError, /:uuid/)
      expect(item.with(id: 2).changes).to eq({id: [1, 2]})

      log_class = Class.new(ValueRecord::Record) do
        primary_key false
        fields :id, :message
      end
      log = snapshot(log_class, id: 1, message: "hello")
      expect(log.with(id: 2).changes).to eq({id: [1, 2]})

      unsaved = User.new(first_name: "Sam")
      assigned = unsaved.with(id: 42)
      reassigned = assigned.with(id: 99)
      expect(assigned.id).to eq(42)
      expect(reassigned.id).to eq(99)
      expect(reassigned.persisted?).to be(false)
    end
  end

  describe "optional type conversion before freezing and comparison" do
    it "casts values in new and with through bound codecs before comparing against baseline and primary key" do
      recorded_fields = []
      integer_codec = Class.new do
        define_method(:cast) do |value, field: nil|
          recorded_fields << field
          return nil if value.nil?

          Integer(value)
        end
      end.new

      strip_codec = Class.new do
        def cast(value)
          value&.strip
        end
      end.new

      model = Class.new(ValueRecord::Record)
      model.bind_schema(%i[id lock_version label], types: {id: integer_codec, lock_version: integer_codec, label: strip_codec})

      expect(model.attribute_types).to eq({id: integer_codec, lock_version: integer_codec, label: strip_codec}).and be_frozen

      unsaved = model.new(id: "7", lock_version: "1", label: "  hello  ")
      expect(unsaved.id).to eq(7)
      expect(unsaved.lock_version).to eq(1)
      expect(unsaved.label).to eq("hello")
      expect(recorded_fields).to eq(%i[id lock_version])

      persisted = snapshot(model, id: 42, lock_version: 2, label: "draft")

      unchanged = persisted.with(lock_version: "2", label: "  draft ")
      expect(unchanged.lock_version).to eq(2)
      expect(unchanged.label).to eq("draft")
      expect(unchanged.changes).to eq({})
      expect(unchanged.changed?).to be(false)

      bumped = persisted.with(lock_version: "3")
      expect(bumped.lock_version).to eq(3)
      expect(bumped.changes).to eq({lock_version: [2, 3]})
      expect(bumped.changed?(:lock_version)).to be(true)

      reverted = bumped.with(lock_version: "2")
      expect(reverted.changes).to eq({})
      expect(reverted.changed?).to be(false)

      same_pk = persisted.with(id: "42")
      expect(same_pk.id).to eq(42)
      expect(same_pk.changes).to eq({})

      expect { persisted.with(id: "99") }.to raise_error(ValueRecord::ImmutablePrimaryKeyError, /:id/)
    end

    it "supports attribute_types DSL, validates codec objects, and drops codecs for removed columns on schema rebind" do
      integer_codec = Class.new do
        def cast(value, field: nil)
          value.nil? ? nil : Integer(value)
        end
      end.new

      model = Class.new(ValueRecord::Record) do
        fields :id, :count
        attribute_types count: integer_codec
      end

      expect(model.new(id: 1, count: "5").count).to eq(5)
      expect { model.attribute_types = {count: Object.new} }.to raise_error(ArgumentError, /cast/)
      expect { model.attribute_types = "bad" }.to raise_error(ArgumentError, /Hash/)

      model.bind_schema(%i[id])
      expect(model.attribute_types).to eq({})
    end
  end

  describe "deep immutability of changes and caller inputs" do
    it "freezes changes deeply, protects caller-owned mutable inputs without freezing them, and rejects cyclic values" do
      model = Class.new(ValueRecord::Record) do
        fields :id, :name, :metadata
      end

      original = snapshot(model, id: 1, name: "Sam", metadata: {tags: ["a"]})

      new_name = +"Samuel"
      tags = [+"ruby"]
      metadata = {tags: tags}

      edited = original.with(name: new_name, metadata: metadata)

      expect(new_name).not_to be_frozen
      expect(tags).not_to be_frozen
      expect(metadata).not_to be_frozen

      new_name.upcase!
      tags.first.upcase!
      tags << "mutated"
      metadata[:extra] = true

      expect(edited.name).to eq("Samuel").and be_frozen
      expect(edited.metadata).to eq({tags: ["ruby"]}).and be_frozen
      expect(edited.metadata[:tags]).to be_frozen
      expect(edited.metadata[:tags].first).to be_frozen

      expect(edited.changes).to eq(
        {
          name: ["Sam", "Samuel"],
          metadata: [{tags: ["a"]}, {tags: ["ruby"]}]
        }
      ).and be_frozen

      expect { edited.changes[:name] = nil }.to raise_error(FrozenError)
      expect { edited.changes[:name] << "x" }.to raise_error(FrozenError)
      expect { edited.changes[:name][0].upcase! }.to raise_error(FrozenError)
      expect { edited.changes[:name][1].upcase! }.to raise_error(FrozenError)
      expect { edited.changes[:metadata][0][:tags] << "x" }.to raise_error(FrozenError)
      expect { edited.changes[:metadata][1][:tags] << "x" }.to raise_error(FrozenError)
      expect { edited.changes[:metadata][1][:tags].first.upcase! }.to raise_error(FrozenError)

      cyclic = []
      cyclic << cyclic
      expect { original.with(metadata: cyclic) }.to raise_error(ValueRecord::CyclicValueError, /cyclic/i)
    end
  end

  describe "unsaved records" do
    it "returns a new frozen unsaved record from with and reports empty changes and changed? == false" do
      user_class = build_user_class
      unsaved = user_class.new(first_name: "Sam", last_name: "Rivera")
      renamed = unsaved.with(first_name: "Samuel")

      expect(unsaved).to be_frozen
      expect(unsaved.persisted?).to be(false)
      expect(unsaved.new_record?).to be(true)
      expect(unsaved.changes).to eq({}).and be_frozen
      expect(unsaved.changed?).to be(false)
      expect(unsaved.changed?(:first_name)).to be(false)

      expect(renamed).to be_frozen
      expect(renamed.persisted?).to be(false)
      expect(renamed.new_record?).to be(true)
      expect(renamed.first_name).to eq("Samuel")
      expect(renamed.last_name).to eq("Rivera")
      expect(renamed.changes).to eq({}).and be_frozen
      expect(renamed.changed?).to be(false)
      expect(renamed.changed?(:first_name)).to be(false)
    end
  end
end
