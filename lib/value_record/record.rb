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

    Caster = Data.define(:key, :codec, :accepts_field_keyword, :trusted_frozen)
    private_constant :Caster

    class GeneratedReaders < Module
    end
    private_constant :GeneratedReaders

    @schema_members = [].freeze
    @schema_member_index = EMPTY_TYPES
    @schema_loaded = false
    @explicit_fields = false
    @attribute_readers_module = nil
    @primary_key = :id
    @primary_key_explicit = false
    @attribute_types = EMPTY_TYPES
    @explicit_attribute_types = EMPTY_TYPES
    @attribute_casters = EMPTY_TYPES
    @schema_casters = [].freeze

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
        @schema_members
      end

      def schema_loaded?
        @schema_loaded
      end

      def primary_key(name = UNSPECIFIED)
        return @primary_key if name.equal?(UNSPECIFIED)

        self.primary_key = name
      end

      def primary_key=(name)
        @primary_key = normalize_primary_key(name)
        @primary_key_explicit = true
      end

      def primary_key_explicit?
        @primary_key_explicit
      end

      def attribute_types(types = UNSPECIFIED)
        return @attribute_types if types.equal?(UNSPECIFIED)

        self.attribute_types = types
      end

      def attribute_types=(types)
        normalized = normalize_attribute_types(types)
        @explicit_attribute_types = normalized
        @attribute_types = normalized
        rebuild_casters!
      end

      attr_reader :explicit_attribute_types

      def fields(*names, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        normalized = bind_schema(names, primary_key: primary_key, types: types)
        @explicit_fields = true
        @primary_key_explicit = true unless primary_key.equal?(UNSPECIFIED)
        @explicit_attribute_types = normalize_attribute_types(types) unless types.equal?(UNSPECIFIED)
        normalized
      end

      def bind_schema(columns, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        normalized = normalize_field_names(columns)
        resolved_primary_key = primary_key.equal?(UNSPECIFIED) ? @primary_key : normalize_primary_key(primary_key)
        resolved_types = if types.equal?(UNSPECIFIED)
          @attribute_types.slice(*normalized).freeze
        else
          normalize_attribute_types(types)
        end
        @schema_members = normalized
        @schema_member_index = normalized.each_with_object({}) { |col, idx| idx[col] = true }.freeze
        @schema_loaded = true
        @primary_key = resolved_primary_key
        @attribute_types = resolved_types
        rebuild_casters!
        sync_attribute_readers(normalized)
        normalized
      end

      def new(*positional, **keyword)
        unless schema_loaded?
          label = name || inspect
          raise SchemaNotLoadedError, "schema not loaded for #{label}; bind schema or declare fields"
        end

        if !positional.empty?
          unless keyword.empty?
            raise ArgumentError, "cannot mix positional and keyword arguments"
          end
          unless positional.length == @schema_members.length
            raise ArgumentError, "wrong number of arguments (given #{positional.length}, expected #{@schema_members.length})"
          end

          attributes = build_new_positional_attributes(positional)
          return allocate_record(attributes, baseline: nil, persisted: false, members: @schema_members)
        end

        attributes = build_new_keyword_attributes(keyword)
        allocate_record(attributes, baseline: nil, persisted: false, members: @schema_members)
      end

      private

      def initialize_record_class_state(primary_key: :id, primary_key_explicit: false, explicit_attribute_types: EMPTY_TYPES)
        @schema_members = [].freeze
        @schema_member_index = EMPTY_TYPES
        @schema_loaded = false
        @explicit_fields = false
        @attribute_readers_module = nil
        @primary_key = primary_key
        @primary_key_explicit = primary_key_explicit
        @explicit_attribute_types = explicit_attribute_types
        @attribute_types = explicit_attribute_types
        @attribute_casters = EMPTY_TYPES
        @schema_casters = [].freeze
        rebuild_casters! unless @attribute_types.empty?
      end

      def rebuild_casters!
        casters_by_key = {}
        @attribute_types.each do |key, codec|
          casters_by_key[key] = build_caster(key, codec)
        end
        @attribute_casters = casters_by_key.empty? ? EMPTY_TYPES : casters_by_key.freeze

        @schema_casters = @schema_members.map do |key|
          @attribute_casters[key] || Caster.new(key: key, codec: nil, accepts_field_keyword: false, trusted_frozen: false)
        end.freeze
      end

      def build_caster(key, codec)
        trusted = defined?(Types) && Types.respond_to?(:trusted_builtin_codec?) && Types.trusted_builtin_codec?(codec)
        accepts_field = trusted || codec_accepts_field_keyword?(codec)
        Caster.new(key: key, codec: codec, accepts_field_keyword: accepts_field, trusted_frozen: trusted)
      end

      def build_new_positional_attributes(positional)
        attrs = {}
        casters = @schema_casters
        i = 0
        len = casters.length
        while i < len
          caster = casters[i]
          attrs[caster.key] = cast_and_freeze_with_caster(caster, positional[i])
          i += 1
        end
        attrs.freeze
      end

      def build_new_keyword_attributes(keyword)
        unless keyword.empty?
          member_index = @schema_member_index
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
        casters = @schema_casters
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
        return attributes if @attribute_casters.empty?

        cast = {}
        attributes.each do |key, value|
          cast[key] = cast_attribute_value(key, value)
        end
        cast
      end

      def cast_attribute_value(key, value)
        caster = @attribute_casters[key]
        return value unless caster

        if caster.accepts_field_keyword
          caster.codec.cast(value, field: key)
        else
          caster.codec.cast(value)
        end
      end

      def cast_and_freeze_attribute_value(key, value)
        caster = @attribute_casters[key]
        return ValueFreezer.freeze_copy(value) unless caster

        cast_and_freeze_with_caster(caster, value)
      end

      def codec_accepts_field_keyword?(codec)
        codec.method(:cast).parameters.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
        end
      end

      def normalize_primary_key(name)
        return nil if name.nil? || name == false

        normalize_field_name(name)
      end

      def normalize_field_name(column)
        unless column.is_a?(Symbol) || column.is_a?(String)
          raise ArgumentError, "invalid field name: #{column.inspect} (expected Symbol or String)"
        end

        name_str = column.to_s
        unless FIELD_NAME_PATTERN.match?(name_str)
          raise ArgumentError, "invalid field name: #{column.inspect}"
        end

        name_str.to_sym
      end

      def normalize_field_names(columns)
        unless columns.is_a?(Array) && !columns.empty?
          raise ArgumentError, "schema requires a non-empty list of field names"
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
        resolved_members = members || @schema_members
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
        resolved_members = (@schema_members == keys) ? @schema_members : keys.freeze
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
        resolved_members = (@schema_members == keys) ? @schema_members : keys.freeze

        resolved_baseline = if baseline.equal?(UNSPECIFIED) || baseline.nil?
          nil
        else
          normalize_snapshot_attributes(baseline)
        end

        allocate_record(normalized, baseline: resolved_baseline, persisted: !!persisted, members: resolved_members)
      end

      def bind_inferred_schema(columns)
        return if @explicit_fields
        return if @schema_loaded && @schema_members == columns

        bind_schema(columns)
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
        existing = mod.instance_methods(false)

        (existing - columns).each do |removed_key|
          mod.remove_method(removed_key)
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
        if pk && normalized.key?(pk) && @baseline&.key?(pk) && !normalized[pk].eql?(@baseline[pk])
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
      return true if @attributes == other_attrs

      attributes_equal?(@attributes, other_attrs, strict: false)
    end

    def eql?(other)
      return false unless other.instance_of?(self.class)

      other_attrs = other.instance_variable_get(:@attributes)
      return true if @attributes.eql?(other_attrs)

      attributes_equal?(@attributes, other_attrs, strict: true)
    end

    def hash
      [self.class, @attributes].hash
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
        if self.class.method_defined?(sym) && self.class.instance_method(sym).owner.is_a?(GeneratedReaders)
          return @attributes.key?(sym)
        end
      end

      super
    end

    private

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

    def attributes_equal?(left, right, strict:)
      return false unless left.size == right.size

      left.all? do |key, value|
        right.key?(key) && attribute_values_equal?(value, right[key], strict:)
      end
    end

    def attribute_values_equal?(current, previous, strict:)
      if strict
        return false unless current.instance_of?(previous.class)
        if defined?(Types::ArrayCodec) && Types::ArrayCodec.dimensional_array?(current) &&
            Types::ArrayCodec.pg_dimensions(current) != Types::ArrayCodec.pg_dimensions(previous)
          return false
        end
        return true if current.eql?(previous)
      elsif current == previous
        return true
      end
      if nan_value?(current) && nan_value?(previous)
        return strict ? current.instance_of?(previous.class) : true
      end

      if current.is_a?(Array) && previous.is_a?(Array)
        return false if strict && !current.instance_of?(previous.class)
        return false unless current.length == previous.length

        i = 0
        len = current.length
        while i < len
          return false unless attribute_values_equal?(current[i], previous[i], strict:)
          i += 1
        end
        return true
      end

      if current.is_a?(Hash) && previous.is_a?(Hash)
        return false if strict && !current.instance_of?(previous.class)
        return false unless current.size == previous.size

        return current.all? { |k, v| previous.key?(k) && attribute_values_equal?(v, previous[k], strict:) }
      end

      false
    end

    def same_attribute_value?(current, previous)
      attribute_values_equal?(current, previous, strict: true)
    end

    def nan_value?(value)
      (value.is_a?(Float) && value.nan?) ||
        (defined?(::BigDecimal) && value.is_a?(::BigDecimal) && value.nan?)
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
