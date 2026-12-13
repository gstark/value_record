# frozen_string_literal: true

require "value_record/associations/state"
require "value_record/errors"
require "value_record/value_freezer"

module ValueRecord
  class SchemaNotLoadedError < Error
  end

  class ImmutablePrimaryKeyError < Error
  end

  class RecordNotPersistedError < Error
  end

  module ColumnName
    def self.valid?(name)
      name.bytesize <= 63 && /\A[[:alnum:]_][[:alnum:]_$]*(?:[ -][[:alnum:]_$]+)*\z/.match?(name)
    end
  end
  private_constant :ColumnName

  class Record
    FIELD_NAME_PATTERN = /\A[[:alpha:]_][[:alnum:]_$]*\z/
    private_constant :FIELD_NAME_PATTERN

    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    EMPTY_CHANGES = {}.freeze
    private_constant :EMPTY_CHANGES

    EMPTY_ASSOCIATIONS = {}.freeze
    private_constant :EMPTY_ASSOCIATIONS

    EMPTY_TYPES = {}.freeze
    private_constant :EMPTY_TYPES

    EMPTY_MEMBERS = [].freeze
    private_constant :EMPTY_MEMBERS

    Caster = Data.define(:key, :codec, :accepts_field_keyword, :trusted_frozen)
    private_constant :Caster

    SchemaState = Data.define(:members, :member_index, :attribute_types, :attribute_casters, :schema_casters, :loaded)
    private_constant :SchemaState

    UNLOADED_SCHEMA_STATE = SchemaState.new(
      members: EMPTY_MEMBERS,
      member_index: EMPTY_TYPES,
      attribute_types: EMPTY_TYPES,
      attribute_casters: EMPTY_TYPES,
      schema_casters: EMPTY_MEMBERS,
      loaded: false
    )
    private_constant :UNLOADED_SCHEMA_STATE

    module AttributeAccess
      def [](key)
        @attributes[key.to_sym]
      end
    end
    private_constant :AttributeAccess

    class GeneratedReaders < Module
    end
    private_constant :GeneratedReaders

    @schema_mutex = Mutex.new
    @schema_state = UNLOADED_SCHEMA_STATE
    @explicit_fields = false
    @attribute_readers_module = nil
    @primary_key = :id
    @primary_key_explicit = false
    @explicit_attribute_types = EMPTY_TYPES

    class << self
      def inherited(subclass)
        super
        subclass.send(
          :initialize_record_class_state,
          primary_key: @primary_key,
          primary_key_explicit: @primary_key_explicit,
          explicit_attribute_types: @explicit_attribute_types
        )
      end

      def members
        @schema_state.members
      end

      def schema_loaded?
        @schema_state.loaded
      end

      def primary_key(name = UNSPECIFIED)
        return @primary_key if name.equal?(UNSPECIFIED)

        self.primary_key = name
      end

      def primary_key=(name)
        normalized = normalize_primary_key(name, explicit: true)
        @schema_mutex.synchronize do
          @primary_key = normalized
          @primary_key_explicit = true
        end
      end

      def primary_key_explicit?
        @primary_key_explicit
      end

      def attribute_types(types = UNSPECIFIED)
        return @schema_state.attribute_types if types.equal?(UNSPECIFIED)

        self.attribute_types = types
      end

      def attribute_types=(types)
        normalized = normalize_attribute_types(types)
        @schema_mutex.synchronize do
          current = @schema_state
          @explicit_attribute_types = normalized
          @schema_state = build_schema_state(
            members: current.members,
            member_index: current.member_index,
            attribute_types: normalized,
            loaded: current.loaded
          )
        end
      end

      attr_reader :explicit_attribute_types

      def fields(*names, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        raise ArgumentError, "schema requires a non-empty list of field names" if names.empty?

        @schema_mutex.synchronize do
          bind_schema_locked(names, primary_key: primary_key, types: types, explicit: true)
        end
      end

      def bind_schema(columns, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        @schema_mutex.synchronize do
          bind_schema_locked(columns, primary_key: primary_key, types: types, explicit: false)
        end
      end

      def new(*positional, **keyword)
        state = @schema_state
        unless state.loaded
          label = name || inspect
          raise SchemaNotLoadedError, "schema not loaded for #{label}; bind schema or declare fields"
        end

        if !positional.empty?
          unless keyword.empty?
            raise ArgumentError, "cannot mix positional and keyword arguments"
          end
          unless positional.length == state.members.length
            raise ArgumentError, "wrong number of arguments (given #{positional.length}, expected #{state.members.length})"
          end

          attributes = build_new_positional_attributes(positional, state)
          return allocate_record(attributes, baseline: nil, persisted: false, members: state.members)
        end

        attributes = build_new_keyword_attributes(keyword, state)
        allocate_record(attributes, baseline: nil, persisted: false, members: state.members)
      end

      private

      def initialize_record_class_state(primary_key: :id, primary_key_explicit: false, explicit_attribute_types: EMPTY_TYPES)
        @schema_mutex = Mutex.new
        @explicit_fields = false
        @attribute_readers_module = nil
        @primary_key = primary_key
        @primary_key_explicit = primary_key_explicit
        @explicit_attribute_types = explicit_attribute_types
        @schema_state = if explicit_attribute_types.empty?
          UNLOADED_SCHEMA_STATE
        else
          build_schema_state(
            members: EMPTY_MEMBERS,
            member_index: EMPTY_TYPES,
            attribute_types: explicit_attribute_types,
            loaded: false
          )
        end
      end

      def bind_schema_locked(columns, primary_key:, types:, explicit:)
        normalized = normalize_field_names(columns)
        normalized.each { |name| validate_declared_name!(name) } if explicit
        resolved_primary_key = primary_key.equal?(UNSPECIFIED) ? @primary_key : normalize_primary_key(primary_key, explicit: explicit)
        resolved_types = if types.equal?(UNSPECIFIED)
          @schema_state.attribute_types.slice(*normalized).freeze
        else
          normalize_attribute_types(types)
        end
        member_index = normalized.each_with_object({}) { |col, idx| idx[col] = true }.freeze
        next_state = build_schema_state(
          members: normalized,
          member_index: member_index,
          attribute_types: resolved_types,
          loaded: true
        )

        # Update readers before publishing @schema_state so lock-free readers
        # never observe a loaded schema with missing readers or stale casters.
        sync_attribute_readers(normalized)

        @primary_key = resolved_primary_key
        if explicit
          @explicit_fields = true
          @primary_key_explicit = true unless primary_key.equal?(UNSPECIFIED)
          @explicit_attribute_types = resolved_types unless types.equal?(UNSPECIFIED)
        end
        @schema_state = next_state
        normalized
      end

      def build_schema_state(members:, member_index:, attribute_types:, loaded:)
        casters_by_key = {}
        attribute_types.each do |key, codec|
          casters_by_key[key] = build_caster(key, codec)
        end
        attribute_casters = casters_by_key.empty? ? EMPTY_TYPES : casters_by_key.freeze

        schema_casters = if members.empty?
          EMPTY_MEMBERS
        else
          members.map do |key|
            attribute_casters[key] || Caster.new(key: key, codec: nil, accepts_field_keyword: false, trusted_frozen: false)
          end.freeze
        end

        SchemaState.new(
          members: members,
          member_index: member_index,
          attribute_types: attribute_types,
          attribute_casters: attribute_casters,
          schema_casters: schema_casters,
          loaded: loaded
        )
      end

      def build_caster(key, codec)
        trusted = defined?(Types) && Types.respond_to?(:trusted_builtin_codec?) && Types.trusted_builtin_codec?(codec)
        accepts_field = trusted || codec_accepts_field_keyword?(codec)
        Caster.new(key: key, codec: codec, accepts_field_keyword: accepts_field, trusted_frozen: trusted)
      end

      def build_new_positional_attributes(positional, state)
        attrs = {}
        casters = state.schema_casters
        i = 0
        len = casters.length
        while i < len
          caster = casters[i]
          attrs[caster.key] = cast_and_freeze_with_caster(caster, positional[i])
          i += 1
        end
        attrs.freeze
      end

      def build_new_keyword_attributes(keyword, state)
        unless keyword.empty?
          member_index = state.member_index
          unknown = nil
          keyword.each_key do |key|
            next if member_index.key?(key)

            (unknown ||= []) << key
          end
          if unknown
            raise ArgumentError, "unknown attribute#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
          end
        end

        attrs = {}
        casters = state.schema_casters
        i = 0
        len = casters.length
        while i < len
          caster = casters[i]
          key = caster.key
          attrs[key] = cast_and_freeze_with_caster(caster, keyword.fetch(key, nil))
          i += 1
        end
        attrs.freeze
      end

      def cast_and_freeze_with_caster(caster, value)
        codec = caster.codec
        if codec
          cast = caster.accepts_field_keyword ? codec.cast(value, field: caster.key) : codec.cast(value)
          caster.trusted_frozen ? cast : ValueFreezer.freeze_copy(cast)
        else
          ValueFreezer.freeze_copy(value)
        end
      end

      def normalize_attribute_types(types)
        return EMPTY_TYPES if types.nil?
        unless types.is_a?(Hash)
          raise ArgumentError, "attribute types must be a Hash (got #{types.class})"
        end

        normalized = {}
        types.each do |key, codec|
          sym = normalize_field_name(key)
          if normalized.key?(sym)
            raise ArgumentError, "duplicate attribute type: #{sym.inspect}"
          end
          unless codec.respond_to?(:cast)
            raise ArgumentError, "attribute type for #{sym.inspect} must respond to #cast"
          end

          normalized[sym] = codec
        end

        normalized.freeze
      end

      def cast_attributes(attributes)
        casters = @schema_state.attribute_casters
        return attributes if casters.empty?

        cast = {}
        attributes.each do |key, value|
          caster = casters[key]
          cast[key] = caster ? cast_with_caster(caster, value) : value
        end
        cast
      end

      def cast_attribute_value(key, value)
        caster = @schema_state.attribute_casters[key]
        return value unless caster

        cast_with_caster(caster, value)
      end

      def cast_with_caster(caster, value)
        if caster.accepts_field_keyword
          caster.codec.cast(value, field: caster.key)
        else
          caster.codec.cast(value)
        end
      end

      def cast_and_freeze_attribute_value(key, value)
        caster = @schema_state.attribute_casters[key]
        return ValueFreezer.freeze_copy(value) unless caster

        cast_and_freeze_with_caster(caster, value)
      end

      def codec_accepts_field_keyword?(codec)
        codec.method(:cast).parameters.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
        end
      end

      def normalize_primary_key(name, explicit:)
        return nil if name.nil? || name == false

        key = normalize_field_name(name)
        validate_declared_name!(key) if explicit
        key
      end

      def validate_declared_name!(name)
        raise ArgumentError, "invalid field name: #{name.inspect}" unless FIELD_NAME_PATTERN.match?(name)
      end

      def normalize_field_name(column)
        unless column.is_a?(Symbol) || column.is_a?(String)
          raise ArgumentError, "invalid field name: #{column.inspect} (expected Symbol or String)"
        end

        name_str = column.to_s
        unless ColumnName.valid?(name_str)
          raise ArgumentError, "invalid field name: #{column.inspect}"
        end

        name_str.to_sym
      end

      def normalize_field_names(columns)
        unless columns.is_a?(Array)
          raise ArgumentError, "schema requires an Array of field names"
        end

        seen = {}
        columns.map do |column|
          sym = normalize_field_name(column)
          if seen.key?(sym)
            raise ArgumentError, "duplicate field name: #{sym.inspect}"
          end

          seen[sym] = true
          sym
        end.freeze
      end

      def allocate_record(attributes, baseline:, persisted:, loaded_associations: EMPTY_ASSOCIATIONS, members: nil)
        instance = allocate
        instance.send(:initialize_record, attributes, baseline, persisted, loaded_associations, members)
        instance
      end

      def hydrate_trusted(attributes, persisted: true, loaded_associations: EMPTY_ASSOCIATIONS, members: nil)
        resolved_members = members || @schema_state.members
        baseline = persisted ? attributes : nil
        allocate_record(
          attributes,
          baseline: baseline,
          persisted: persisted,
          loaded_associations: loaded_associations,
          members: resolved_members
        )
      end

      def with_loaded_associations(record, loaded_map)
        validate_record_instance!(record)
        loaded = Associations::State.merge(self, record.instance_variable_get(:@loaded_associations), loaded_map)
        allocate_record(record.instance_variable_get(:@attributes),
          baseline: record.instance_variable_get(:@baseline),
          persisted: record.instance_variable_get(:@persisted),
          loaded_associations: loaded,
          members: record.members)
      end

      def with_trusted_loaded_associations(record, loaded_map)
        allocate_record(record.instance_variable_get(:@attributes),
          baseline: record.instance_variable_get(:@baseline),
          persisted: record.instance_variable_get(:@persisted),
          loaded_associations: loaded_map,
          members: record.members)
      end

      def from_read_row(attributes)
        normalized = normalize_snapshot_attributes(attributes)
        keys = normalized.keys
        bind_inferred_schema(keys)
        current_members = @schema_state.members
        resolved_members = (current_members == keys) ? current_members : keys.freeze
        allocate_record(normalized, baseline: normalized, persisted: true, members: resolved_members)
      end

      def from_write_row(record, returned_attributes)
        validate_record_instance!(record)
        unless returned_attributes.is_a?(Hash) && !returned_attributes.empty?
          raise ArgumentError, "returned row attributes must be a non-empty Hash"
        end

        from_read_row(returned_attributes)
      end

      def rebaseline_unchanged(record)
        validate_record_instance!(record)
        unless record.persisted?
          raise RecordNotPersistedError, "cannot update an unsaved #{name || inspect}"
        end
        if record.changed?
          raise ArgumentError, "record has unsaved changes"
        end

        attributes = record.instance_variable_get(:@attributes)
        baseline = record.instance_variable_get(:@baseline)
        return record if attributes.equal?(baseline) && record.instance_variable_get(:@loaded_associations).empty?

        clean_attributes = baseline || attributes
        allocate_record(clean_attributes, baseline: clean_attributes, persisted: true, members: record.members)
      end

      def validate_record_instance!(record)
        return if record.instance_of?(self)

        raise TypeError, "expected #{name || inspect}, got #{record.class}"
      end

      def instantiate_snapshot(attributes, baseline: UNSPECIFIED, persisted: true)
        return from_read_row(attributes) if baseline.equal?(UNSPECIFIED) && persisted

        normalized = normalize_snapshot_attributes(attributes)
        keys = normalized.keys
        bind_inferred_schema(keys)
        current_members = @schema_state.members
        resolved_members = (current_members == keys) ? current_members : keys.freeze

        resolved_baseline = if baseline.equal?(UNSPECIFIED) || baseline.nil?
          nil
        else
          normalize_snapshot_attributes(baseline)
        end

        allocate_record(normalized, baseline: resolved_baseline, persisted: !!persisted, members: resolved_members)
      end

      def bind_inferred_schema(columns)
        return if @explicit_fields
        state = @schema_state
        return if state.loaded && state.members == columns

        @schema_mutex.synchronize do
          return if @explicit_fields
          current = @schema_state
          return if current.loaded && current.members == columns

          bind_schema_locked(columns, primary_key: UNSPECIFIED, types: UNSPECIFIED, explicit: false)
        end
      end

      def normalize_snapshot_attributes(attributes)
        unless attributes.is_a?(Hash) && !attributes.empty?
          raise ArgumentError, "expected a non-empty Hash of attributes"
        end

        symbolized = {}
        attributes.each do |key, value|
          sym = normalize_field_name(key)
          if symbolized.key?(sym)
            raise ArgumentError, "duplicate attribute: #{sym.inspect}"
          end

          symbolized[sym] = value
        end

        ValueFreezer.freeze_attributes(cast_attributes(symbolized))
      end

      def attribute_readers_module
        return @attribute_readers_module if @attribute_readers_module

        # Readers live in an included module so domain methods defined on the
        # model class take precedence and live schema changes never touch them.
        @attribute_readers_module = GeneratedReaders.new
        include(@attribute_readers_module)

        @attribute_readers_module
      end

      def sync_attribute_readers(columns)
        mod = attribute_readers_module
        # Expose indexed access when a column cannot use ordinary reader syntax.
        mod.include(AttributeAccess) unless columns.all? { |name| FIELD_NAME_PATTERN.match?(name) }
        existing = mod.instance_methods(false)

        (existing - columns).each do |removed_key|
          mod.remove_method(removed_key) if mod.method_defined?(removed_key, false)
        end

        (columns - existing).each do |added_key|
          # Keep Record and Object protocol methods intact; shadowed columns stay readable via to_h.
          next if reserved_reader?(added_key)

          mod.define_method(added_key) do
            @attributes.fetch(added_key) do
              ::Kernel.raise ::NoMethodError, "undefined method '#{added_key}' for an instance of #{self.class}"
            end
          end
        end
      end

      def reserved_reader?(name)
        RESERVED_READERS.key?(name)
      end
    end

    attr_reader :changes, :loaded_associations, :members

    def association_loaded?(name)
      @loaded_associations.key?(Associations::State.reflection!(self.class, name).name)
    end

    def association(name)
      reflection = Associations::State.reflection!(self.class, name)
      @loaded_associations.fetch(reflection.name) do
        ::Kernel.raise Associations::AssociationNotLoadedError, "association #{reflection.name.inspect} is not loaded on #{self.class}"
      end
    end

    def persisted?
      @persisted
    end

    def new_record?
      !@persisted
    end

    def with(**updates)
      return self if updates.empty?

      normalized = {}
      updates.each do |key, value|
        sym = normalize_attribute_key(key)
        if normalized.key?(sym)
          ::Kernel.raise ::ArgumentError, "duplicate attribute: #{sym.inspect}"
        end

        normalized[sym] = if @attributes.key?(sym) && same_attribute_value?(value, @attributes[sym])
          @attributes[sym]
        else
          self.class.send(:cast_and_freeze_attribute_value, sym, value)
        end
      end

      if @persisted
        pk = self.class.primary_key
        if pk && normalized.key?(pk) && @baseline&.key?(pk) && !same_attribute_value?(normalized[pk], @baseline[pk])
          ::Kernel.raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on a persisted #{self.class}"
        end
      end

      next_attributes = @attributes.merge(normalized).freeze
      loaded = Associations::State.after_update(self.class, @loaded_associations, @attributes, normalized)
      self.class.send(:allocate_record, next_attributes,
        baseline: @baseline, persisted: @persisted, loaded_associations: loaded, members: @members)
    end

    def changed?(attribute = nil)
      return !@changes.empty? if attribute.nil?

      @changes.key?(normalize_attribute_key(attribute))
    end

    def to_h(&block)
      return ValueFreezer.freeze_copy(@attributes.to_h(&block)) if block

      @attributes
    end

    def deconstruct
      @attributes.values.freeze
    end

    def deconstruct_keys(keys)
      return @attributes if keys.nil?
      unless keys.is_a?(Array)
        ::Kernel.raise ::TypeError, "wrong argument type #{keys.class} (expected Array or nil)"
      end

      @attributes.slice(*keys).freeze
    end

    def ==(other)
      # History and loaded associations do not contribute to value equality.
      return false unless other.instance_of?(self.class)

      other_attrs = other.instance_variable_get(:@attributes)
      return true if @attributes.equal?(other_attrs)

      ValueEquality.attributes_equal?(@attributes, other_attrs)
    end

    def eql?(other)
      return false unless other.instance_of?(self.class)

      other_attrs = other.instance_variable_get(:@attributes)
      return true if @attributes.equal?(other_attrs)

      ValueEquality.attributes_eql?(@attributes, other_attrs)
    end

    def hash
      ValueEquality.attributes_hash(self.class, @attributes)
    end

    def inspect
      label = self.class.name || self.class.inspect
      pairs = @attributes.map { |key, value| "#{key}=#{value.inspect}" }
      pairs << "loaded_associations=#{@loaded_associations.keys.inspect}" unless @loaded_associations.empty?
      pairs.empty? ? "#<#{label}>" : "#<#{label} #{pairs.join(", ")}>"
    end
    alias_method :to_s, :inspect

    def respond_to?(method_name, include_all = false)
      if method_name.is_a?(Symbol) || method_name.is_a?(String)
        sym = method_name.to_sym
        if self.class.method_defined?(sym)
          begin
            if self.class.instance_method(sym).owner.is_a?(GeneratedReaders)
              return @attributes.key?(sym)
            end
          rescue ::NameError
            # A concurrent schema rebind dropped the generated reader; fall through.
          end
        end
      end

      super
    end

    private

    def marshal_dump
      [@attributes, @baseline, @persisted, @loaded_associations, @members]
    end

    def marshal_load(state)
      unless state.is_a?(Array) && state.length == 5
        raise ArgumentError, "invalid marshaled #{self.class} state"
      end

      deep_freeze_unmarshaled(state)
      initialize_record(*state)
    end

    def deep_freeze_unmarshaled(value, visited = {}.compare_by_identity)
      return value if value.nil? || value.equal?(true) || value.equal?(false) || value.is_a?(Numeric) || value.is_a?(Symbol)
      return value if visited.key?(value)

      visited[value] = true
      case value
      when Array
        value.each { |item| deep_freeze_unmarshaled(item, visited) }
      when Hash
        default = Hash.instance_method(:default).bind_call(value)
        deep_freeze_unmarshaled(default, visited) unless default.nil?
        value.each do |k, v|
          deep_freeze_unmarshaled(k, visited)
          deep_freeze_unmarshaled(v, visited)
        end
      when Range
        deep_freeze_unmarshaled(value.begin, visited)
        deep_freeze_unmarshaled(value.end, visited)
      when Struct
        Struct.instance_method(:each).bind_call(value) { |item| deep_freeze_unmarshaled(item, visited) }
      when ::Data
        ::Data.instance_method(:to_h).bind_call(value).each_value { |item| deep_freeze_unmarshaled(item, visited) }
      else
        if defined?(::Set) && value.is_a?(::Set)
          value.each { |item| deep_freeze_unmarshaled(item, visited) }
        end
      end

      Kernel.instance_method(:instance_variables).bind_call(value).each do |ivar|
        deep_freeze_unmarshaled(Kernel.instance_method(:instance_variable_get).bind_call(value, ivar), visited)
      end
      Kernel.instance_method(:freeze).bind_call(value) unless value.frozen?
      value
    end

    def method_missing(method_name, *args, **kwargs, &block)
      if @attributes.key?(method_name)
        unless args.empty? && kwargs.empty?
          given = args.length + (kwargs.empty? ? 0 : 1)
          ::Kernel.raise ::ArgumentError, "wrong number of arguments (given #{given}, expected 0)"
        end

        return @attributes[method_name]
      end

      super
    end

    def respond_to_missing?(method_name, include_private = false)
      @attributes.key?(method_name) || super
    end

    def initialize_record(attributes, baseline, persisted, loaded_associations, members = nil)
      @loaded_associations = loaded_associations
      @attributes = attributes
      @members = members || @attributes.keys.freeze
      @baseline = baseline
      @persisted = persisted
      @changes = compute_changes(attributes, baseline, persisted)
      freeze
    end

    def initialize_trusted_fast(attributes, persisted, members)
      @loaded_associations = EMPTY_ASSOCIATIONS
      @attributes = attributes
      @members = members
      @baseline = persisted ? attributes : nil
      @persisted = persisted
      @changes = EMPTY_CHANGES
      freeze
    end

    def normalize_attribute_key(key)
      sym = case key
      when Symbol
        key
      when String
        key.to_sym
      end

      return sym if sym && @attributes.key?(sym)

      ::Kernel.raise ::ArgumentError, "unknown attribute: #{key.inspect}"
    end

    def compute_changes(attributes, baseline, persisted)
      return EMPTY_CHANGES unless persisted && baseline
      return EMPTY_CHANGES if attributes.equal?(baseline)

      diff = {}
      attributes.each do |key, current|
        # Strict eql? avoids conflating numeric types (0 vs 0.0) or falsy boundaries
        # while still treating equal values (and NaN == NaN) as unchanged.
        if !baseline.key?(key) || !same_attribute_value?(current, baseline[key])
          diff[key] = [baseline[key], current].freeze
        end
      end

      diff.empty? ? EMPTY_CHANGES : diff.freeze
    end

    def same_attribute_value?(current, previous)
      ValueEquality.eql?(current, previous)
    end

    RESERVED_KERNEL_METHODS = %i[
      abort at_exit autoload autoload? binding block_given? caller caller_locations
      catch eval exec exit exit! fail fork format lambda load loop proc raise
      require require_relative spawn sprintf syscall system throw trap warn
    ].freeze
    private_constant :RESERVED_KERNEL_METHODS

    RESERVED_READERS = (
      Object.public_instance_methods(true) +
      instance_methods(false) +
      private_instance_methods(false) +
      RESERVED_KERNEL_METHODS
    ).each_with_object({}) { |name, hash| hash[name] = true }.freeze
    private_constant :RESERVED_READERS
  end
end
