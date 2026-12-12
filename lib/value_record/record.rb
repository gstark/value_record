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
    FIELD_NAME_PATTERN = /\A[[:alpha:]_][[:alnum:]_]*\z/
    private_constant :FIELD_NAME_PATTERN

    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    EMPTY_CHANGES = {}.freeze
    private_constant :EMPTY_CHANGES

    EMPTY_ASSOCIATIONS = {}.freeze
    private_constant :EMPTY_ASSOCIATIONS

    EMPTY_TYPES = {}.freeze
    private_constant :EMPTY_TYPES

    class GeneratedReaders < Module
    end
    private_constant :GeneratedReaders

    @schema_members = [].freeze
    @schema_loaded = false
    @explicit_fields = false
    @attribute_readers_module = nil
    @primary_key = :id
    @attribute_types = EMPTY_TYPES

    class << self
      def inherited(subclass)
        super
        subclass.send(:initialize_record_class_state, primary_key: @primary_key)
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
      end

      def attribute_types(types = UNSPECIFIED)
        return @attribute_types if types.equal?(UNSPECIFIED)

        self.attribute_types = types
      end

      def attribute_types=(types)
        @attribute_types = normalize_attribute_types(types)
      end

      def fields(*names, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        normalized = bind_schema(names, primary_key: primary_key, types: types)
        @explicit_fields = true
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
        @schema_loaded = true
        @primary_key = resolved_primary_key
        @attribute_types = resolved_types
        sync_attribute_readers(normalized)
        normalized
      end

      def new(*positional, **keyword)
        unless schema_loaded?
          label = name || inspect
          raise SchemaNotLoadedError, "schema not loaded for #{label}; bind schema or declare fields"
        end

        coerced = cast_attributes(coerce_new_attributes(positional, keyword))
        attributes = ValueFreezer.freeze_attributes(coerced)
        allocate_record(attributes, baseline: nil, persisted: false)
      end

      private

      def initialize_record_class_state(primary_key: :id)
        @schema_members = [].freeze
        @schema_loaded = false
        @explicit_fields = false
        @attribute_readers_module = nil
        @primary_key = primary_key
        @attribute_types = EMPTY_TYPES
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
        return attributes if @attribute_types.empty?

        attributes.each_with_object({}) do |(key, value), cast|
          cast[key] = cast_attribute_value(key, value)
        end
      end

      def cast_attribute_value(key, value)
        codec = @attribute_types[key]
        return value unless codec

        if codec_accepts_field_keyword?(codec)
          codec.cast(value, field: key)
        else
          codec.cast(value)
        end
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

      def coerce_new_attributes(positional, keyword)
        if !positional.empty? && !keyword.empty?
          raise ArgumentError, "cannot mix positional and keyword arguments"
        end

        if !positional.empty?
          unless positional.length == members.length
            raise ArgumentError, "wrong number of arguments (given #{positional.length}, expected #{members.length})"
          end

          return members.zip(positional).to_h
        end

        unknown = keyword.keys - members
        unless unknown.empty?
          raise ArgumentError, "unknown attribute#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
        end

        members.each_with_object({}) { |key, hash| hash[key] = keyword.fetch(key, nil) }
      end

      def allocate_record(attributes, baseline:, persisted:, loaded_associations: EMPTY_ASSOCIATIONS)
        instance = allocate
        instance.send(:initialize_record, attributes, baseline, persisted, loaded_associations)
        instance
      end

      def with_loaded_associations(record, loaded_map)
        validate_record_instance!(record)
        loaded = Associations::State.merge(self, record.instance_variable_get(:@loaded_associations), loaded_map)
        allocate_record(record.instance_variable_get(:@attributes),
          baseline: record.instance_variable_get(:@baseline),
          persisted: record.instance_variable_get(:@persisted),
          loaded_associations: loaded)
      end

      def from_read_row(attributes)
        normalized = normalize_snapshot_attributes(attributes)
        bind_inferred_schema(normalized.keys)
        allocate_record(normalized, baseline: normalized, persisted: true)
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
        allocate_record(clean_attributes, baseline: clean_attributes, persisted: true)
      end

      def validate_record_instance!(record)
        return if record.instance_of?(self)

        raise TypeError, "expected #{name || inspect}, got #{record.class}"
      end

      def instantiate_snapshot(attributes, baseline: UNSPECIFIED, persisted: true)
        return from_read_row(attributes) if baseline.equal?(UNSPECIFIED) && persisted

        normalized = normalize_snapshot_attributes(attributes)
        bind_inferred_schema(normalized.keys)

        resolved_baseline = if baseline.equal?(UNSPECIFIED) || baseline.nil?
          nil
        else
          normalize_snapshot_attributes(baseline)
        end

        allocate_record(normalized, baseline: resolved_baseline, persisted: !!persisted)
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
          # These fields remain in the attribute hash without hiding association access.
          next if added_key == :association || added_key == :loaded_associations

          mod.define_method(added_key) do
            return @attributes[added_key] if @attributes.key?(added_key)

            raise NoMethodError, "undefined method '#{added_key}' for an instance of #{self.class}"
          end
        end
      end
    end

    attr_reader :changes, :loaded_associations, :members

    def association_loaded?(name)
      @loaded_associations.key?(Associations::State.reflection!(self.class, name).name)
    end

    def association(name)
      reflection = Associations::State.reflection!(self.class, name)
      @loaded_associations.fetch(reflection.name) do
        raise Associations::AssociationNotLoadedError, "association #{reflection.name.inspect} is not loaded on #{self.class}"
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
          raise ArgumentError, "duplicate attribute: #{sym.inspect}"
        end

        normalized[sym] = ValueFreezer.freeze_copy(self.class.send(:cast_attribute_value, sym, value))
      end

      if @persisted
        pk = self.class.primary_key
        if pk && normalized.key?(pk) && @baseline&.key?(pk) && !normalized[pk].eql?(@baseline[pk])
          raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on a persisted #{self.class}"
        end
      end

      next_attributes = @attributes.merge(normalized).freeze
      loaded = Associations::State.after_update(self.class, @loaded_associations, @attributes, normalized)
      self.class.send(:allocate_record, next_attributes,
        baseline: @baseline, persisted: @persisted, loaded_associations: loaded)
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
        raise TypeError, "wrong argument type #{keys.class} (expected Array or nil)"
      end

      @attributes.slice(*keys).freeze
    end

    def ==(other)
      # History and loaded associations do not contribute to value equality.
      other.instance_of?(self.class) && @attributes == other.instance_variable_get(:@attributes)
    end

    def eql?(other)
      other.instance_of?(self.class) && @attributes.eql?(other.instance_variable_get(:@attributes))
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
          raise ArgumentError, "wrong number of arguments (given #{given}, expected 0)"
        end

        return @attributes[method_name]
      end

      super
    end

    def respond_to_missing?(method_name, include_private = false)
      @attributes.key?(method_name) || super
    end

    def initialize_record(attributes, baseline, persisted, loaded_associations)
      @loaded_associations = loaded_associations
      @attributes = attributes
      @members = @attributes.keys.freeze
      @baseline = baseline
      @persisted = persisted
      @changes = compute_changes(attributes, baseline, persisted)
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

      raise ArgumentError, "unknown attribute: #{key.inspect}"
    end

    def compute_changes(attributes, baseline, persisted)
      return EMPTY_CHANGES unless persisted && baseline
      return EMPTY_CHANGES if attributes.equal?(baseline)

      diff = {}
      attributes.each do |key, current|
        # Strict eql? avoids conflating numeric types (0 vs 0.0) or falsy boundaries
        # while still treating equal values after codec conversion as unchanged.
        if !baseline.key?(key) || !current.eql?(baseline[key])
          diff[key] = [baseline[key], current].freeze
        end
      end

      diff.empty? ? EMPTY_CHANGES : diff.freeze
    end
  end
end
