# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "value_record/record"

RSpec.describe ValueRecord::Record do
  describe "cold boot and schema state" do
    it "starts unloaded with zero DB I/O and raises SchemaNotLoadedError on .new" do
      user_class = Class.new(described_class)
      stub_const("User", user_class)

      expect(ValueRecord::SchemaNotLoadedError).to be < ValueRecord::Error
      expect(User.schema_loaded?).to be(false)
      expect(User.members).to eq([]).and be_frozen
      expect { User.new(first_name: "Sam") }.to raise_error(ValueRecord::SchemaNotLoadedError, /User/)
    end

    it "isolates schema state across sibling subclasses" do
      user_class = Class.new(described_class) do
        fields :id, :email
      end
      account_class = Class.new(described_class)

      expect(user_class.schema_loaded?).to be(true)
      expect(user_class.members).to eq(%i[id email])
      expect(account_class.schema_loaded?).to be(false)
      expect(account_class.members).to eq([])
      expect { account_class.new(id: 1) }.to raise_error(ValueRecord::SchemaNotLoadedError)
    end
  end

  describe "fields, schema binding, and construction" do
    it "validates explicit field names and rejects empty, duplicate, invalid, or non-Symbol/String names" do
      user_class = Class.new(described_class)

      expect { user_class.fields }.to raise_error(ArgumentError)
      expect { user_class.fields(:id, :id) }.to raise_error(ArgumentError, /duplicate/i)
      expect { user_class.fields(:id, "id") }.to raise_error(ArgumentError, /duplicate/i)
      expect { user_class.fields(:id, 123) }.to raise_error(ArgumentError)
      expect { user_class.fields(:id, nil) }.to raise_error(ArgumentError)
      expect { user_class.fields(:id, "") }.to raise_error(ArgumentError)
      expect { user_class.fields(:id, "bad name") }.to raise_error(ArgumentError)
      expect { user_class.fields(:id, :"123invalid") }.to raise_error(ArgumentError)
      expect(user_class.schema_loaded?).to be(false)

      normalized = user_class.fields(:id, "first_name", :last_name)
      expect(normalized).to eq(%i[id first_name last_name]).and be_frozen
      expect(user_class.members).to eq(%i[id first_name last_name]).and be_frozen
    end

    it "constructs frozen records from keyword arguments with nil defaults and rejects unknown attributes" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name, :active
      end

      user = user_class.new(last_name: "Rivera", first_name: "Sam", active: false)
      blank = user_class.new

      expect(user).to be_frozen
      expect(user.id).to be_nil
      expect(user.first_name).to eq("Sam")
      expect(user.last_name).to eq("Rivera")
      expect(user.active).to be(false)
      expect(blank.id).to be_nil
      expect(blank.first_name).to be_nil

      expect { user_class.new(first_name: "Sam", role: "admin") }
        .to raise_error(ArgumentError, /role/)
      expect { user_class.new("first_name" => "Sam") }
        .to raise_error(ArgumentError, /first_name/)
    end

    it "constructs frozen records from positional arguments, enforces exact arity, and rejects mixing positional and keyword args" do
      user_class = Class.new(described_class)
      user_class.bind_schema(%w[id first_name last_name])

      user = user_class.new(42, "Sam", "Rivera")

      expect(user).to be_frozen
      expect(user.id).to eq(42)
      expect(user.first_name).to eq("Sam")
      expect(user.last_name).to eq("Rivera")

      expect { user_class.new(42, "Sam") }.to raise_error(ArgumentError, /given 2, expected 3/)
      expect { user_class.new(42, "Sam", "Rivera", "extra") }.to raise_error(ArgumentError, /given 4, expected 3/)
      expect { user_class.new(42, first_name: "Sam") }.to raise_error(ArgumentError, /mix/i)
    end
  end

  describe "readers and domain methods" do
    it "supports domain methods and gives user-defined methods precedence over generated readers" do
      user_class = Class.new(described_class) do
        def full_name
          "#{first_name} #{last_name}"
        end

        def email
          super&.downcase
        end
      end

      user_class.bind_schema(%i[id first_name last_name email])
      user = user_class.new(id: 42, first_name: "Sam", last_name: "Rivera", email: "SAM@EXAMPLE.COM")

      expect(user.full_name).to eq("Sam Rivera")
      expect(user.email).to eq("sam@example.com")

      # Rebinding schema without :email must not remove the user-defined method.
      user_class.bind_schema(%i[id first_name last_name])
      expect(user_class.instance_methods(false)).to include(:email)
    end
  end

  describe "to_h, members, and pattern matching" do
    it "returns frozen members and to_h, and supports to_h with a transform block" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name
      end

      user = user_class.new(last_name: "Rivera", first_name: "Sam", id: 42)

      expect(user.members).to eq(%i[id first_name last_name]).and be_frozen
      expect(user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"}).and be_frozen
      expect(user.to_h.keys).to eq(%i[id first_name last_name])
      expect(user.to_h { |key, value| [key.to_s, value] }).to eq(
        {"id" => 42, "first_name" => "Sam", "last_name" => "Rivera"}
      )
    end

    it "supports positional and keyword pattern matching with deconstruct and deconstruct_keys" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name, :email
      end
      stub_const("User", user_class)

      user = User.new(id: 42, first_name: "Sam", last_name: "Rivera", email: nil)

      expect(user.deconstruct).to eq([42, "Sam", "Rivera", nil])
      expect(user.deconstruct_keys(nil)).to eq({id: 42, first_name: "Sam", last_name: "Rivera", email: nil})
      expect(user.deconstruct_keys(%i[first_name unknown])).to eq({first_name: "Sam"})
      expect { user.deconstruct_keys(:first_name) }.to raise_error(TypeError, /Array or nil/)

      matched_keyword = case user
      in User(first_name: "Sam", last_name: last, email: nil)
        last
      else
        nil
      end
      expect(matched_keyword).to eq("Rivera")

      matched_unknown = case user
      in User(first_name: "Sam", nonexistent: _)
        true
      else
        false
      end
      expect(matched_unknown).to be(false)

      matched_positional = case user
      in User[42, "Sam", last, *]
        last
      else
        nil
      end
      expect(matched_positional).to eq("Rivera")
    end
  end

  describe "snapshot vs unsaved distinction" do
    it "distinguishes unsaved .new instances from database snapshots without exposing public persistence forging" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name
      end
      stub_const("User", user_class)

      unsaved = User.new(id: 42, first_name: "Sam", last_name: "Rivera")
      snapshot = User.send(:instantiate_snapshot, {"id" => 42, "first_name" => "Sam", "last_name" => "Rivera"})

      expect(unsaved).to be_frozen
      expect(unsaved.persisted?).to be(false)
      expect(unsaved.new_record?).to be(true)

      expect(snapshot).to be_frozen
      expect(snapshot.persisted?).to be(true)
      expect(snapshot.new_record?).to be(false)
      expect(snapshot.id).to eq(42)
      expect(snapshot.first_name).to eq("Sam")

      expect(User).not_to respond_to(:instantiate_snapshot)
      expect(User).not_to respond_to(:allocate_snapshot)
      expect(User).not_to respond_to(:from_database)
      expect(unsaved).not_to respond_to(:persisted=)
      expect(unsaved).not_to respond_to(:mark_persisted)
    end

    it "does not overwrite explicit fields when hydrating an internal snapshot" do
      user_class = Class.new(described_class) do
        fields :id, :first_name
      end

      snapshot = user_class.send(:instantiate_snapshot, {id: 42, first_name: "Sam", extra_col: "x"})

      expect(user_class.members).to eq(%i[id first_name])
      expect(snapshot.members).to eq(%i[id first_name extra_col])
    end
  end

  describe "equality, hashing, and inspect" do
    it "treats unsaved records, fresh snapshots, and snapshots with different baselines as equal values and identical Hash keys" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name
      end
      stub_const("User", user_class)

      unsaved = User.new(id: 42, first_name: "Samuel", last_name: "Rivera")
      fresh_snapshot = User.send(:instantiate_snapshot, {id: 42, first_name: "Samuel", last_name: "Rivera"})
      edited_snapshot = User.send(
        :instantiate_snapshot,
        {id: 42, first_name: "Samuel", last_name: "Rivera"},
        baseline: {id: 42, first_name: "Sam", last_name: "Rivera"},
        persisted: true
      )

      expect(unsaved == fresh_snapshot).to be(true)
      expect(fresh_snapshot == edited_snapshot).to be(true)
      expect(unsaved == edited_snapshot).to be(true)

      expect(unsaved.eql?(fresh_snapshot)).to be(true)
      expect(fresh_snapshot.eql?(edited_snapshot)).to be(true)
      expect(unsaved.eql?(edited_snapshot)).to be(true)

      expect(unsaved.hash).to eq(fresh_snapshot.hash)
      expect(fresh_snapshot.hash).to eq(edited_snapshot.hash)

      lookup = {unsaved => :found}
      expect(lookup[fresh_snapshot]).to eq(:found)
      expect(lookup[edited_snapshot]).to eq(:found)

      expected_inspect = '#<User id=42, first_name="Samuel", last_name="Rivera">'
      expect(unsaved.inspect).to eq(expected_inspect)
      expect(fresh_snapshot.inspect).to eq(expected_inspect)
      expect(edited_snapshot.inspect).to eq(expected_inspect)
      expect(edited_snapshot.to_s).to eq(expected_inspect)
      expect(edited_snapshot.inspect).not_to include("baseline")
      expect(edited_snapshot.inspect).not_to include("persisted")
    end

    it "distinguishes differing attribute values, numeric types under eql?, and differing subclasses" do
      user_class = Class.new(described_class) do
        fields :id, :first_name
      end
      other_class = Class.new(described_class) do
        fields :id, :first_name
      end
      stub_const("User", user_class)
      stub_const("OtherUser", other_class)

      sam = User.new(id: 42, first_name: "Sam")
      different_name = User.new(id: 42, first_name: "Samuel")
      float_id = User.new(id: 42.0, first_name: "Sam")
      other_user = OtherUser.new(id: 42, first_name: "Sam")

      expect(sam == different_name).to be(false)
      expect(sam.eql?(different_name)).to be(false)

      expect(sam == float_id).to be(true)
      expect(sam.eql?(float_id)).to be(false)
      expect({sam => :int}[float_id]).to be_nil

      expect(sam == other_user).to be(false)
      expect(sam.eql?(other_user)).to be(false)
      expect({sam => :user}[other_user]).to be_nil
    end
  end

  describe "live schema changes" do
    it "preserves class identity and isolates old snapshots when a column is added" do
      user_class = Class.new(described_class)
      stub_const("User", user_class)

      initial_object_id = User.object_id
      old_user = User.send(:instantiate_snapshot, {id: 42, first_name: "Sam", last_name: "Rivera"})
      new_user = User.send(:instantiate_snapshot, {id: 42, first_name: "Sam", last_name: "Rivera", nickname: "Sammy"})

      expect(User.object_id).to eq(initial_object_id)
      expect(old_user.instance_of?(User)).to be(true)
      expect(new_user.instance_of?(User)).to be(true)

      expect(old_user).to be_frozen
      expect(old_user.members).to eq(%i[id first_name last_name])
      expect(old_user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"})
      expect(old_user.respond_to?(:nickname)).to be(false)
      expect { old_user.nickname }.to raise_error(NoMethodError, /nickname/)

      expect(new_user.members).to eq(%i[id first_name last_name nickname])
      expect(new_user.respond_to?(:nickname)).to be(true)
      expect(new_user.nickname).to eq("Sammy")
    end

    it "preserves class identity and keeps earlier snapshots readable when a column is removed" do
      user_class = Class.new(described_class)
      stub_const("User", user_class)

      User.bind_schema(%i[id first_name last_name])
      initial_object_id = User.object_id
      old_user = User.send(:instantiate_snapshot, {id: 42, first_name: "Sam", last_name: "Rivera"})

      User.bind_schema(%i[id first_name])
      new_user = User.send(:instantiate_snapshot, {id: 42, first_name: "Sam"})

      expect(User.object_id).to eq(initial_object_id)
      expect(User.members).to eq(%i[id first_name])

      expect(old_user).to be_frozen
      expect(old_user.members).to eq(%i[id first_name last_name])
      expect(old_user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"})
      expect(old_user.respond_to?(:last_name)).to be(true)
      expect(old_user.last_name).to eq("Rivera")
      expect { old_user.last_name("extra") }.to raise_error(ArgumentError)

      expect(new_user.members).to eq(%i[id first_name])
      expect(new_user.to_h).to eq({id: 42, first_name: "Sam"})
      expect(new_user.respond_to?(:last_name)).to be(false)
      expect { new_user.last_name }.to raise_error(NoMethodError, /last_name/)
      expect { User.new(id: 42, first_name: "Sam", last_name: "Rivera") }
        .to raise_error(ArgumentError, /last_name/)
    end
  end

  describe "minimal instance API" do
    it "keeps persistence, validation, callback, and query methods off instances" do
      user_class = Class.new(described_class) do
        fields :id, :first_name, :last_name
      end

      user = user_class.new(id: 42, first_name: "Sam", last_name: "Rivera")
      forbidden_methods = %i[
        save save! destroy destroy! delete delete! reload update update!
        valid? invalid? validate errors
        before_save after_save
        where order limit find find_by first first! all count exists?
      ]

      forbidden_methods.each do |method_name|
        expect(user).not_to respond_to(method_name)
      end

      expect(described_class.public_instance_methods(false)).to contain_exactly(
        :==, :eql?, :hash, :inspect, :to_s,
        :members, :to_h, :deconstruct, :deconstruct_keys,
        :persisted?, :new_record?, :respond_to?,
        :association, :association_loaded?, :loaded_associations,
        :with, :changes, :changed?
      )
    end

    it "allocates zero objects on warm generated attribute reader calls" do
      user_class = Class.new(described_class) do
        fields :id, :first_name
      end

      user = user_class.new(id: 42, first_name: "Ada")
      user.id
      user.first_name

      base_start = GC.stat(:total_allocated_objects)
      base_end = GC.stat(:total_allocated_objects)
      stat_overhead = base_end - base_start

      before_count = GC.stat(:total_allocated_objects)
      100.times do
        user.id
        user.first_name
      end
      after_count = GC.stat(:total_allocated_objects)

      expect(after_count - before_count - stat_overhead).to eq(0)
    end
  end

  describe "dependency isolation", :isolation do
    it "loads and constructs records without loading pg or Rails features" do
      script = <<~'RUBY'
        class OfflineUser < ValueRecord::Record
          fields :id, :first_name
        end

        user = OfflineUser.new(first_name: "Sam")
        abort "Expected frozen record" unless user.frozen? && user.first_name == "Sam"
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      RUBY

      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/record", "-e", script)
        expect(status).to be_success, stderr
      end
    end
  end
end
