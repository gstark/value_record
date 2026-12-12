# frozen_string_literal: true

require "spec_helper"
require "value_record/record"

RSpec.describe ValueRecord::Record, "persistence baselines" do
  describe ".from_read_row" do
    it "builds a clean deeply frozen persisted snapshot, casts via bound codecs, and auto-binds inferred schemas" do
      integer_codec = Class.new do
        def cast(value, field: nil)
          value.nil? ? nil : Integer(value)
        end
      end.new

      inferred_model = Class.new(ValueRecord::Record) do
        attribute_types id: integer_codec, lock_version: integer_codec
      end

      raw_name = +"Sam"
      raw_tags = [+"ruby"]
      raw_row = {
        "id" => "42",
        "first_name" => raw_name,
        "tags" => raw_tags,
        "lock_version" => "0"
      }

      snapshot = inferred_model.send(:from_read_row, raw_row)

      expect(raw_name).not_to be_frozen
      expect(raw_tags).not_to be_frozen
      expect(raw_tags.first).not_to be_frozen
      expect(raw_row).not_to be_frozen

      raw_name.upcase!
      raw_tags.first.upcase!
      raw_tags << "mutated"
      raw_row["id"] = "999"

      expect(snapshot).to be_frozen
      expect(snapshot.persisted?).to be(true)
      expect(snapshot.new_record?).to be(false)
      expect(snapshot.changes).to eq({}).and be_frozen
      expect(snapshot.changed?).to be(false)
      expect(snapshot.id).to eq(42)
      expect(snapshot.first_name).to eq("Sam").and be_frozen
      expect(snapshot.tags).to eq(["ruby"]).and be_frozen
      expect(snapshot.tags.first).to be_frozen
      expect(snapshot.lock_version).to eq(0)
      expect(snapshot.instance_variable_get(:@baseline)).to equal(snapshot.to_h)

      expect(inferred_model.schema_loaded?).to be(true)
      expect(inferred_model.members).to eq(%i[id first_name tags lock_version])

      explicit_model = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end

      explicit_snapshot = explicit_model.send(:from_read_row, {"id" => 1, "first_name" => "Ada", "extra" => "kept"})
      expect(explicit_model.members).to eq(%i[id first_name])
      expect(explicit_snapshot.members).to eq(%i[id first_name extra])
      expect(explicit_snapshot.extra).to eq("kept")

      expect { explicit_model.send(:from_read_row, {}) }.to raise_error(ArgumentError)
      expect { explicit_model.send(:from_read_row, nil) }.to raise_error(ArgumentError)
      expect { explicit_model.send(:from_read_row, {:id => 1, "id" => 2}) }.to raise_error(ArgumentError, /duplicate/i)
    end
  end

  describe ".from_write_row" do
    it "establishes a clean baseline with generated fields after update while leaving original and edited records untouched" do
      integer_codec = Class.new do
        def cast(value, field: nil)
          value.nil? ? nil : Integer(value)
        end
      end.new

      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name, :last_name, :updated_at, :lock_version
        attribute_types id: integer_codec, lock_version: integer_codec
      end
      stub_const("User", user_class)

      loaded_at = Time.utc(2026, 1, 1, 12, 0, 0)
      saved_at = Time.utc(2026, 1, 1, 12, 5, 0)
      user = User.send(
        :from_read_row,
        {id: 42, first_name: "Sam", last_name: "Rivera", updated_at: loaded_at, lock_version: 0}
      )
      renamed = user.with(first_name: "Samuel")

      returned_name = +"Samuel"
      returned_row = {
        "id" => "42",
        "first_name" => returned_name,
        "last_name" => "Rivera",
        "updated_at" => saved_at,
        "lock_version" => "1"
      }

      saved = User.send(:from_write_row, renamed, returned_row)

      expect(returned_name).not_to be_frozen
      returned_name.upcase!

      expect(saved).to be_frozen
      expect(saved).not_to equal(user)
      expect(saved).not_to equal(renamed)
      expect(saved.persisted?).to be(true)
      expect(saved.new_record?).to be(false)
      expect(saved.id).to eq(42)
      expect(saved.first_name).to eq("Samuel").and be_frozen
      expect(saved.last_name).to eq("Rivera")
      expect(saved.updated_at).to eq(saved_at).and be_frozen
      expect(saved.lock_version).to eq(1)
      expect(saved.changes).to eq({}).and be_frozen
      expect(saved.changed?).to be(false)

      expect(user.first_name).to eq("Sam")
      expect(user.updated_at).to eq(loaded_at)
      expect(user.lock_version).to eq(0)
      expect(user.changes).to eq({})
      expect(user.changed?).to be(false)

      expect(renamed.first_name).to eq("Samuel")
      expect(renamed.updated_at).to eq(loaded_at)
      expect(renamed.lock_version).to eq(0)
      expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect(renamed.changed?).to be(true)

      subsequent = saved.with(first_name: "Sam")
      expect(subsequent.changes).to eq({first_name: ["Samuel", "Sam"]})
      expect(subsequent.changed?).to be(true)
      expect(subsequent.changed?(:first_name)).to be(true)
    end

    it "builds a persisted snapshot with generated fields from an unsaved draft while leaving the draft unsaved" do
      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name, :last_name, :created_at
      end
      stub_const("User", user_class)

      draft = User.new(first_name: "Sam", last_name: "Rivera")
      created_at = Time.utc(2026, 2, 1, 9, 30, 0)
      created = User.send(
        :from_write_row,
        draft,
        {"id" => 42, "first_name" => "Sam", "last_name" => "Rivera", "created_at" => created_at}
      )

      expect(created).to be_frozen
      expect(created.persisted?).to be(true)
      expect(created.new_record?).to be(false)
      expect(created.id).to eq(42)
      expect(created.created_at).to eq(created_at)
      expect(created.changes).to eq({}).and be_frozen
      expect(created.changed?).to be(false)

      expect(draft).to be_frozen
      expect(draft.persisted?).to be(false)
      expect(draft.new_record?).to be(true)
      expect(draft.id).to be_nil
      expect(draft.created_at).to be_nil
      expect(draft.changes).to eq({})
      expect(draft.changed?).to be(false)

      after_create_edit = created.with(first_name: "Samuel")
      expect(after_create_edit.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect(after_create_edit.changed?).to be(true)
    end

    it "validates exact record class and non-empty returned row hashes" do
      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end
      admin_class = Class.new(user_class) do
        fields :id, :first_name
      end
      other_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end
      stub_const("User", user_class)
      stub_const("AdminUser", admin_class)
      stub_const("OtherRecord", other_class)

      user = User.new(first_name: "Sam")
      admin = AdminUser.new(first_name: "Ada")
      other = OtherRecord.new(first_name: "Lin")

      expect { User.send(:from_write_row, other, {id: 1, first_name: "Lin"}) }
        .to raise_error(TypeError, /expected User, got OtherRecord/)
      expect { User.send(:from_write_row, admin, {id: 1, first_name: "Ada"}) }
        .to raise_error(TypeError, /expected User, got AdminUser/)
      expect { User.send(:from_write_row, {id: 1}, {id: 1, first_name: "Sam"}) }
        .to raise_error(TypeError, /expected User, got Hash/)

      expect { User.send(:from_write_row, user, {}) }
        .to raise_error(ArgumentError)
      expect { User.send(:from_write_row, user, nil) }
        .to raise_error(ArgumentError)
      expect { User.send(:from_write_row, user, %i[id first_name]) }
        .to raise_error(ArgumentError)
    end

    it "leaves original, edited, and unsaved records untouched when persistence fails before or during rebaselining" do
      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name, :metadata
      end
      stub_const("User", user_class)

      original = User.send(:from_read_row, {id: 42, first_name: "Sam", metadata: {role: "member"}})
      edited = original.with(first_name: "Samuel")
      draft = User.new(first_name: "Jordan", metadata: {role: "guest"})

      failing_write = lambda do |record|
        raise ValueRecord::UniqueViolation, "duplicate email"
      end

      expect { failing_write.call(edited) }.to raise_error(ValueRecord::UniqueViolation)
      expect { failing_write.call(draft) }.to raise_error(ValueRecord::UniqueViolation)

      cyclic = []
      cyclic << cyclic
      expect { User.send(:from_write_row, edited, {id: 42, first_name: "Samuel", metadata: cyclic}) }
        .to raise_error(ValueRecord::CyclicValueError)
      expect { User.send(:from_write_row, draft, {id: 99, first_name: "Jordan", metadata: cyclic}) }
        .to raise_error(ValueRecord::CyclicValueError)

      expect(original.to_h).to eq({id: 42, first_name: "Sam", metadata: {role: "member"}})
      expect(original.persisted?).to be(true)
      expect(original.changes).to eq({})
      expect(original.changed?).to be(false)

      expect(edited.to_h).to eq({id: 42, first_name: "Samuel", metadata: {role: "member"}})
      expect(edited.persisted?).to be(true)
      expect(edited.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect(edited.changed?).to be(true)

      expect(draft.to_h).to eq({id: nil, first_name: "Jordan", metadata: {role: "guest"}})
      expect(draft.persisted?).to be(false)
      expect(draft.new_record?).to be(true)
      expect(draft.changes).to eq({})
      expect(draft.changed?).to be(false)
    end
  end

  describe ".rebaseline_unchanged" do
    it "returns a clean persisted snapshot for already-clean and reverted copies without touching the input" do
      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name, :last_name
      end
      stub_const("User", user_class)

      user = User.send(:from_read_row, {id: 42, first_name: "Sam", last_name: "Rivera"})
      reverted = user.with(first_name: "Samuel").with(first_name: "Sam")

      expect(reverted.changes).to eq({})
      expect(reverted.changed?).to be(false)
      expect(reverted.instance_variable_get(:@attributes)).not_to equal(reverted.instance_variable_get(:@baseline))

      clean_same = User.send(:rebaseline_unchanged, user)
      expect(clean_same).to equal(user)
      expect(clean_same.persisted?).to be(true)
      expect(clean_same.changes).to eq({})
      expect(clean_same.changed?).to be(false)

      clean_reverted = User.send(:rebaseline_unchanged, reverted)
      expect(clean_reverted).to be_frozen
      expect(clean_reverted).not_to equal(reverted)
      expect(clean_reverted).to eq(reverted)
      expect(clean_reverted.eql?(user)).to be(true)
      expect(clean_reverted.persisted?).to be(true)
      expect(clean_reverted.new_record?).to be(false)
      expect(clean_reverted.changes).to eq({}).and be_frozen
      expect(clean_reverted.changed?).to be(false)
      expect(clean_reverted.instance_variable_get(:@attributes))
        .to equal(clean_reverted.instance_variable_get(:@baseline))
      expect(clean_reverted.instance_variable_get(:@baseline))
        .to equal(user.instance_variable_get(:@baseline))

      expect(reverted.changes).to eq({})
      expect(clean_reverted.with(first_name: "Samuel").changes).to eq({first_name: ["Sam", "Samuel"]})
    end

    it "rejects unsaved records, dirty records, and wrong-class objects" do
      expect(ValueRecord::RecordNotPersistedError).to be < ValueRecord::Error

      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end
      admin_class = Class.new(user_class) do
        fields :id, :first_name
      end
      other_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end
      stub_const("User", user_class)
      stub_const("AdminUser", admin_class)
      stub_const("OtherRecord", other_class)

      draft = User.new(first_name: "Sam")
      persisted = User.send(:from_read_row, {id: 42, first_name: "Sam"})
      dirty = persisted.with(first_name: "Samuel")
      admin = AdminUser.send(:from_read_row, {id: 1, first_name: "Ada"})
      other = OtherRecord.send(:from_read_row, {id: 1, first_name: "Lin"})

      expect { User.send(:rebaseline_unchanged, draft) }
        .to raise_error(ValueRecord::RecordNotPersistedError, /cannot update an unsaved User/)
      expect { User.send(:rebaseline_unchanged, dirty) }
        .to raise_error(ArgumentError, /record has unsaved changes/)
      expect { User.send(:rebaseline_unchanged, admin) }
        .to raise_error(TypeError, /expected User, got AdminUser/)
      expect { User.send(:rebaseline_unchanged, other) }
        .to raise_error(TypeError, /expected User, got OtherRecord/)
      expect { User.send(:rebaseline_unchanged, nil) }
        .to raise_error(TypeError, /expected User, got NilClass/)

      expect(draft.persisted?).to be(false)
      expect(dirty.changes).to eq({first_name: ["Sam", "Samuel"]})
    end
  end

  describe "public API surface audit" do
    it "never exposes baseline constructors or change-forging methods on ValueRecord::Record class or instances" do
      forbidden = %i[
        instantiate_snapshot
        from_read_row
        from_write_row
        rebaseline_unchanged
        allocate_record
        mark_saved
        mark_saved!
        reset_changes
        reset_changes!
        clear_changes
        clear_changes!
        persist
        persist!
        save
        save!
        reload
        destroy
      ]

      instance_methods = ValueRecord::Record.public_instance_methods(false)
      class_methods = ValueRecord::Record.singleton_class.public_instance_methods(false)

      expect(instance_methods & forbidden).to eq([])
      expect(class_methods & forbidden).to eq([])

      user_class = Class.new(ValueRecord::Record) do
        fields :id, :first_name
      end
      user = user_class.new(first_name: "Sam")

      forbidden.each do |method_name|
        expect(user_class).not_to respond_to(method_name)
        expect(user).not_to respond_to(method_name)
      end

      expect { user_class.from_read_row({id: 1, first_name: "Sam"}) }.to raise_error(NoMethodError, /private method/)
      expect { user_class.from_write_row(user, {id: 1, first_name: "Sam"}) }.to raise_error(NoMethodError, /private method/)
      expect { user_class.rebaseline_unchanged(user) }.to raise_error(NoMethodError, /private method/)
      expect { user_class.instantiate_snapshot({id: 1, first_name: "Sam"}) }.to raise_error(NoMethodError, /private method/)
    end
  end
end
