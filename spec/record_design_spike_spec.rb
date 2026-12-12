# frozen_string_literal: true

require "spec_helper"

module RecordDesignSpike
  module DataDefinePrototype
    module Record
      def self.define(*members, &block)
        data_class = ::Data.define(*members)
        data_class.class_eval(&block) if block
        data_class
      end
    end
  end

  module ValueClassPrototype
    class SchemaNotLoadedError < StandardError
    end

    class GeneratedReaders < Module
    end

    class Record
      class << self
        def members
          @schema_members || [].freeze
        end

        def schema_loaded?
          !!@schema_loaded
        end

        def fields(*names)
          @explicit_fields = true
          bind_schema(names)
        end

        def scopes
          @scopes ||= {}
        end

        def scope(name, body)
          scopes[name.to_sym] = body
        end

        def bind_schema(columns)
          normalized = columns.map(&:to_sym).freeze
          @schema_members = normalized
          @schema_loaded = true
          sync_attribute_readers(normalized)
          normalized
        end

        def new(*positional, **keyword)
          unless schema_loaded?
            label = name || inspect
            raise SchemaNotLoadedError, "schema not loaded for #{label}; bind schema or declare fields"
          end

          attributes = coerce_new_attributes(positional, keyword)
          allocate_snapshot(attributes, baseline: attributes)
        end

        def hydrate(row)
          attributes = row.transform_keys(&:to_sym).freeze
          bind_schema(attributes.keys) if !@explicit_fields && (!@schema_loaded || @schema_members != attributes.keys)
          allocate_snapshot(attributes, baseline: attributes)
        end

        def generated_reader_only?(method_name)
          method_defined?(method_name) && instance_method(method_name).owner.is_a?(GeneratedReaders)
        end

        private

        def coerce_new_attributes(positional, keyword)
          if !positional.empty? && !keyword.empty?
            raise ArgumentError, "cannot mix positional and keyword arguments"
          end

          if !positional.empty?
            unless positional.length == members.length
              raise ArgumentError, "wrong number of arguments (given #{positional.length}, expected #{members.length})"
            end

            return members.zip(positional).to_h.freeze
          end

          unknown = keyword.keys - members
          unless unknown.empty?
            raise ArgumentError, "unknown keyword#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
          end

          missing = members - keyword.keys
          unless missing.empty?
            raise ArgumentError, "missing keyword#{"s" if missing.length > 1}: #{missing.map(&:inspect).join(", ")}"
          end

          members.each_with_object({}) { |key, hash| hash[key] = keyword.fetch(key) }.freeze
        end

        def allocate_snapshot(attributes, baseline:)
          instance = allocate
          instance.send(:initialize_snapshot, attributes, baseline)
          instance
        end

        def attribute_readers_module
          return @attribute_readers_module if defined?(@attribute_readers_module)

          @attribute_readers_module = GeneratedReaders.new
          include(@attribute_readers_module)

          @attribute_readers_module
        end

        def sync_attribute_readers(columns)
          mod = attribute_readers_module
          existing = mod.instance_methods(false)

          (existing - columns).each do |removed_key|
            mod.remove_method(removed_key)
          end

          (columns - existing).each do |added_key|
            mod.define_method(added_key) do
              return @attributes[added_key] if @attributes.key?(added_key)

              raise NoMethodError, "undefined method '#{added_key}' for an instance of #{self.class}"
            end
          end
        end
      end

      attr_reader :changes

      def members
        @attributes.keys.freeze
      end

      def to_h(&block)
        return @attributes.to_h(&block) if block

        @attributes
      end

      def with(**updates)
        return self if updates.empty?

        updates.each_key do |key|
          unless @attributes.key?(key)
            raise ArgumentError, "unknown attribute: #{key.inspect}"
          end
        end

        self.class.send(:allocate_snapshot, @attributes.merge(updates), baseline: @baseline)
      end

      def ==(other)
        other.instance_of?(self.class) && @attributes == other.to_h
      end

      def eql?(other)
        other.instance_of?(self.class) && @attributes.eql?(other.to_h)
      end

      def hash
        [self.class, @attributes].hash
      end

      def inspect
        label = self.class.name || self.class.inspect
        pairs = @attributes.map { |key, value| "#{key}=#{value.inspect}" }.join(", ")
        pairs.empty? ? "#<#{label}>" : "#<#{label} #{pairs}>"
      end

      def deconstruct
        @attributes.values
      end

      def deconstruct_keys(keys)
        return @attributes if keys.nil?
        unless keys.is_a?(Array)
          raise TypeError, "wrong argument type #{keys.class} (expected Array or nil)"
        end

        @attributes.slice(*keys)
      end

      def respond_to?(method_name, include_all = false)
        sym = method_name.to_sym
        return @attributes.key?(sym) if self.class.generated_reader_only?(sym)

        super
      end

      def method_missing(method_name, *args, **kwargs, &block)
        if @attributes.key?(method_name)
          unless args.empty? && kwargs.empty? && block.nil?
            raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 0)"
          end

          return @attributes[method_name]
        end

        super
      end

      def respond_to_missing?(method_name, include_private = false)
        @attributes.key?(method_name) || super
      end

      private

      def initialize_snapshot(attributes, baseline)
        @attributes = attributes.freeze
        @baseline = baseline.freeze
        @changes = compute_changes
        freeze
      end

      def compute_changes
        diff = {}
        @attributes.each do |key, current_value|
          original_value = @baseline.fetch(key)
          diff[key] = [original_value, current_value].freeze if current_value != original_value
        end
        diff.freeze
      end
    end
  end
end

RSpec.describe "Record design spike" do
  describe "Option A: Record.define wrapping literal ::Data.define" do
    it "supports frozen Data values, with, pattern matching, and domain methods when fields are known up front" do
      user_class = RecordDesignSpike::DataDefinePrototype::Record.define(:id, :first_name, :last_name) do
        def full_name
          "#{first_name} #{last_name}"
        end
      end
      stub_const("DataUser", user_class)

      user = DataUser.new(id: 42, first_name: "Sam", last_name: "Rivera")
      renamed = user.with(first_name: "Samuel")

      expect(user).to be_a(::Data)
      expect(user).to be_frozen
      expect(user.full_name).to eq("Sam Rivera")
      expect(renamed.full_name).to eq("Samuel Rivera")
      expect(user.first_name).to eq("Sam")
      expect(user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"})
      expect(user.members).to eq(%i[id first_name last_name])

      matched_last_name = case user
      in DataUser(first_name: "Sam", last_name: last)
        last
      else
        nil
      end
      expect(matched_last_name).to eq("Rivera")

      matched_positional = case user
      in DataUser[42, "Sam", *]
        true
      else
        false
      end
      expect(matched_positional).to be(true)
    end

    it "cannot support cold-boot inferred fields without upfront members" do
      # Subclassing ::Data directly creates an uninstantiable class because only
      # Data.define classes receive a constructor bound to fixed C-level members.
      direct_subclass = Class.new(::Data)
      expect { direct_subclass.new }.to raise_error(NoMethodError, /new/)

      # Calling Data.define with no members permanently freezes an empty member list.
      empty_data_class = RecordDesignSpike::DataDefinePrototype::Record.define
      expect(empty_data_class.members).to eq([])
      expect { empty_data_class.new(id: 42, first_name: "Sam") }.to raise_error(ArgumentError)
    end

    it "breaks class identity when a schema change adds a column" do
      original_user_class = RecordDesignSpike::DataDefinePrototype::Record.define(:id, :first_name, :last_name)
      stub_const("OriginalDataUser", original_user_class)

      old_user = OriginalDataUser.new(id: 42, first_name: "Sam", last_name: "Rivera")

      # Literal ::Data members are immutable after definition, so adding :nickname
      # requires creating a brand new Data class.
      rebuilt_user_class = RecordDesignSpike::DataDefinePrototype::Record.define(:id, :first_name, :last_name, :nickname)
      new_user = rebuilt_user_class.new(id: 42, first_name: "Sam", last_name: "Rivera", nickname: "Sammy")

      expect(rebuilt_user_class.object_id).not_to eq(original_user_class.object_id)
      expect(old_user.instance_of?(original_user_class)).to be(true)
      expect(new_user.instance_of?(original_user_class)).to be(false)
      expect(new_user.is_a?(original_user_class)).to be(false)

      matched_original_class = case new_user
      in OriginalDataUser(first_name: "Sam")
        true
      else
        false
      end
      expect(matched_original_class).to be(false)
    end

    it "exposes or drops hidden change-tracking baselines under literal Data semantics" do
      # Approach 1: storing baseline as a Data member pollutes public Data behavior.
      member_baseline_class = RecordDesignSpike::DataDefinePrototype::Record.define(:id, :first_name, :_baseline)
      loaded_a = member_baseline_class.new(id: 42, first_name: "Sam", _baseline: {id: 42, first_name: "Sam"})
      edited_to_match = member_baseline_class.new(id: 42, first_name: "Sam", _baseline: {id: 42, first_name: "Samuel"})

      expect(member_baseline_class.members).to include(:_baseline)
      expect(loaded_a.to_h).to have_key(:_baseline)
      expect(loaded_a.inspect).to include("_baseline=")
      expect(loaded_a == edited_to_match).to be(false)

      # Approach 2: storing baseline in an ivar is dropped by built-in Data#with
      # because C-level Data#with constructs via self.class.new(**to_h, **kwargs).
      ivar_baseline_class = RecordDesignSpike::DataDefinePrototype::Record.define(:id, :first_name) do
        attr_reader :baseline

        def initialize(id:, first_name:, baseline: nil)
          @baseline = baseline
          super(id: id, first_name: first_name)
        end
      end

      loaded_b = ivar_baseline_class.new(id: 42, first_name: "Sam", baseline: {id: 42, first_name: "Sam"})
      renamed_b = loaded_b.with(first_name: "Samuel")

      expect(loaded_b.baseline).to eq({id: 42, first_name: "Sam"})
      expect(renamed_b.baseline).to be_nil
    end
  end

  describe "Option B: class User < ValueRecord::Record with Ruby Data semantics" do
    it "preserves User class identity across cold boot, schema binding, and schema changes" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)

      cold_object_id = User.object_id

      User.bind_schema(%i[id first_name last_name])
      first_bind_object_id = User.object_id
      old_user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")

      User.bind_schema(%i[id first_name last_name nickname])
      schema_change_object_id = User.object_id
      new_user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera", nickname: "Sammy")

      expect(first_bind_object_id).to eq(cold_object_id)
      expect(schema_change_object_id).to eq(cold_object_id)
      expect(old_user.instance_of?(User)).to be(true)
      expect(new_user.instance_of?(User)).to be(true)
      expect(old_user.is_a?(RecordDesignSpike::ValueClassPrototype::Record)).to be(true)
      expect(new_user.is_a?(RecordDesignSpike::ValueClassPrototype::Record)).to be(true)
    end

    it "supports keyword pattern matching with deconstruct_keys and ignores unknown keys without raising" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)

      user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera", email: nil)

      matched_last = case user
      in User(first_name: "Sam", last_name: last)
        last
      else
        nil
      end
      expect(matched_last).to eq("Rivera")

      matched_nil_email = case user
      in User(email: nil)
        true
      else
        false
      end
      expect(matched_nil_email).to be(true)

      matched_unknown = case user
      in User(first_name: "Sam", nonexistent: _)
        true
      else
        false
      end
      expect(matched_unknown).to be(false)
      expect(user.deconstruct_keys(%i[first_name nonexistent])).to eq({first_name: "Sam"})
      expect(user.deconstruct_keys(nil)).to eq({id: 42, first_name: "Sam", last_name: "Rivera", email: nil})
    end

    it "supports positional pattern matching with deconstruct in schema member order" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)

      user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")

      matched_rest = case user
      in User[42, "Sam", *]
        true
      else
        false
      end
      expect(matched_rest).to be(true)

      matched_last = case user
      in User[42, "Sam", last]
        last
      else
        nil
      end
      expect(matched_last).to eq("Rivera")
      expect(user.deconstruct).to eq([42, "Sam", "Rivera"])
    end

    it "implements frozen Data value semantics while excluding internal baseline metadata" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      other_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)
      stub_const("OtherUser", other_class)

      sam = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")
      fresh_samuel = User.hydrate(id: 42, first_name: "Samuel", last_name: "Rivera")
      edited_samuel = sam.with(first_name: "Samuel")
      float_id_samuel = User.hydrate(id: 42.0, first_name: "Samuel", last_name: "Rivera")
      other_samuel = OtherUser.hydrate(id: 42, first_name: "Samuel", last_name: "Rivera")

      expect(sam).to be_frozen
      expect(sam.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"}).and be_frozen
      expect(sam.members).to eq(%i[id first_name last_name]).and be_frozen
      expect(sam).not_to respond_to(:save)
      expect(sam).not_to respond_to(:reload)
      expect(sam).not_to respond_to(:destroy)

      # Hidden baseline metadata differs between fresh_samuel and edited_samuel,
      # yet Data equality, hashing, and inspect must compare only public attributes.
      expect(edited_samuel.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect(fresh_samuel.changes).to eq({})
      expect(edited_samuel == fresh_samuel).to be(true)
      expect(edited_samuel.eql?(fresh_samuel)).to be(true)
      expect(edited_samuel.hash).to eq(fresh_samuel.hash)
      expect(edited_samuel.inspect).to eq('#<User id=42, first_name="Samuel", last_name="Rivera">')
      expect(edited_samuel.inspect).to eq(fresh_samuel.inspect)

      expect(fresh_samuel == float_id_samuel).to be(true)
      expect(fresh_samuel.eql?(float_id_samuel)).to be(false)
      expect(fresh_samuel == other_samuel).to be(false)
    end

    it "returns a new frozen instance from with, preserves domain methods and baseline changes, and rejects unknown attributes" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record) do
        def full_name
          "#{first_name} #{last_name}"
        end
      end
      stub_const("User", user_class)

      user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")
      renamed = user.with(first_name: "Samuel")
      reverted = renamed.with(first_name: "Sam")

      expect(user.with).to equal(user)
      expect(renamed).to be_frozen
      expect(renamed.instance_of?(User)).to be(true)
      expect(user.first_name).to eq("Sam")
      expect(user.full_name).to eq("Sam Rivera")
      expect(user.changes).to eq({}).and be_frozen

      expect(renamed.first_name).to eq("Samuel")
      expect(renamed.full_name).to eq("Samuel Rivera")
      expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"]}).and be_frozen
      expect(renamed.changes[:first_name]).to be_frozen

      expect(reverted.changes).to eq({})
      expect(reverted).to eq(user)
      expect { user.with(nickname: "Sammy") }.to raise_error(ArgumentError, /nickname/)
    end

    it "defines an inferred model with scopes and domain methods with zero DB I/O and rejects .new before schema load" do
      db_calls = 0
      db_reader = -> { db_calls += 1 }

      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record) do
        scope :active, -> { db_reader.call }

        def full_name
          "#{first_name} #{last_name}"
        end
      end
      stub_const("User", user_class)

      expect(db_calls).to eq(0)
      expect(User.schema_loaded?).to be(false)
      expect(User.members).to eq([])
      expect(User.scopes.keys).to eq([:active])
      expect { User.new(id: 1, first_name: "Sam", last_name: "Rivera") }
        .to raise_error(RecordDesignSpike::ValueClassPrototype::SchemaNotLoadedError, /User/)

      User.bind_schema(%i[id first_name last_name])

      by_keywords = User.new(id: 42, first_name: "Sam", last_name: "Rivera")
      by_position = User.new(42, "Sam", "Rivera")

      expect(User.schema_loaded?).to be(true)
      expect(by_keywords).to eq(by_position)
      expect(by_keywords.full_name).to eq("Sam Rivera")
      expect(db_calls).to eq(0)
      expect { User.new(id: 42, first_name: "Sam") }.to raise_error(ArgumentError, /missing/)
      expect { User.new(id: 42, first_name: "Sam", last_name: "Rivera", extra: true) }
        .to raise_error(ArgumentError, /unknown/)
    end

    it "constructs unsaved records completely offline when explicit fields are declared" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record) do
        fields :id, :first_name, :last_name

        def full_name
          "#{first_name} #{last_name}"
        end
      end
      stub_const("OfflineUser", user_class)

      unsaved = OfflineUser.new(id: nil, first_name: "Sam", last_name: "Rivera")
      renamed = unsaved.with(first_name: "Samuel")

      expect(OfflineUser.schema_loaded?).to be(true)
      expect(OfflineUser.members).to eq(%i[id first_name last_name])
      expect(unsaved).to be_frozen
      expect(unsaved.id).to be_nil
      expect(unsaved.full_name).to eq("Sam Rivera")
      expect(renamed.full_name).to eq("Samuel Rivera")
      expect(renamed.changes).to eq({first_name: ["Sam", "Samuel"]})
      expect { OfflineUser.new(id: nil, first_name: "Sam", last_name: "Rivera", role: "admin") }
        .to raise_error(ArgumentError, /role/)
    end

    it "handles column addition without changing User class identity or mutating earlier snapshots" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)

      User.bind_schema(%i[id first_name last_name])
      initial_object_id = User.object_id
      old_user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")

      User.bind_schema(%i[id first_name last_name nickname])
      new_user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera", nickname: "Sammy")

      expect(User.object_id).to eq(initial_object_id)
      expect(old_user.instance_of?(User)).to be(true)
      expect(new_user.instance_of?(User)).to be(true)

      expect(old_user).to be_frozen
      expect(old_user.members).to eq(%i[id first_name last_name])
      expect(old_user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"})
      expect(old_user.respond_to?(:nickname)).to be(false)
      expect { old_user.nickname }.to raise_error(NoMethodError, /nickname/)
      expect { old_user.with(nickname: "Sammy") }.to raise_error(ArgumentError, /nickname/)

      expect(new_user.members).to eq(%i[id first_name last_name nickname])
      expect(new_user.nickname).to eq("Sammy")
      updated_new = new_user.with(nickname: "S.")
      expect(updated_new.nickname).to eq("S.")
      expect(updated_new.changes).to eq({nickname: ["Sammy", "S."]})
    end

    it "handles column removal while keeping earlier snapshots readable and rejecting removed columns on new snapshots" do
      user_class = Class.new(RecordDesignSpike::ValueClassPrototype::Record)
      stub_const("User", user_class)

      User.bind_schema(%i[id first_name last_name])
      initial_object_id = User.object_id
      old_user = User.hydrate(id: 42, first_name: "Sam", last_name: "Rivera")

      User.bind_schema(%i[id first_name])
      new_user = User.hydrate(id: 42, first_name: "Sam")

      expect(User.object_id).to eq(initial_object_id)
      expect(User.members).to eq(%i[id first_name])

      expect(old_user).to be_frozen
      expect(old_user.members).to eq(%i[id first_name last_name])
      expect(old_user.to_h).to eq({id: 42, first_name: "Sam", last_name: "Rivera"})
      expect(old_user.respond_to?(:last_name)).to be(true)
      expect(old_user.last_name).to eq("Rivera")

      expect(new_user).to be_frozen
      expect(new_user.members).to eq(%i[id first_name])
      expect(new_user.to_h).to eq({id: 42, first_name: "Sam"})
      expect(new_user.respond_to?(:last_name)).to be(false)
      expect { new_user.last_name }.to raise_error(NoMethodError, /last_name/)
      expect { User.new(id: 42, first_name: "Sam", last_name: "Rivera") }
        .to raise_error(ArgumentError, /last_name/)
      expect { new_user.with(last_name: "Ng") }
        .to raise_error(ArgumentError, /last_name/)
    end
  end
end
