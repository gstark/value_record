# frozen_string_literal: true

require "value_record/errors"
require "value_record/value_freezer"

module ValueRecord
  class SchemaNotLoadedError < Error
  end

  class Record
    FIELD_NAME_PATTERN = /\A[[:alpha:]_][[:alnum:]_]*\z/
    private_constant :FIELD_NAME_PATTERN

    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    class GeneratedReaders < Module
    end
    private_constant :GeneratedReaders

    @schema_members = [].freeze
    @schema_loaded = false
    @explicit_fields = false
    @attribute_readers_module = nil

    class << self
      def inherited(subclass)
        super
        subclass.send(:initialize_record_class_state)
      end

      def members
        @schema_members
      end

      def schema_loaded?
        @schema_loaded
      end

      def fields(*names)
        normalized = bind_schema(names)
        @explicit_fields = true
        normalized
      end

      def bind_schema(columns)
        normalized = normalize_field_names(columns)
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

        attributes = ValueFreezer.freeze_attributes(coerce_new_attributes(positional, keyword))
        allocate_record(attributes, baseline: nil, persisted: false)
      end

      private

      def initialize_record_class_state
        @schema_members = [].freeze
        @schema_loaded = false
        @explicit_fields = false
        @attribute_readers_module = nil
      end

      def normalize_field_names(columns)
        unless columns.is_a?(Array) && !columns.empty?
          raise ArgumentError, "schema requires a non-empty list of field names"
        end

        seen = {}
        columns.map do |column|
          unless column.is_a?(Symbol) || column.is_a?(String)
            raise ArgumentError, "invalid field name: #{column.inspect} (expected Symbol or String)"
          end

          name_str = column.to_s
          unless FIELD_NAME_PATTERN.match?(name_str)
            raise ArgumentError, "invalid field name: #{column.inspect}"
          end

          sym = name_str.to_sym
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

      def allocate_record(attributes, baseline:, persisted:)
        instance = allocate
        instance.send(:initialize_record, attributes, baseline, persisted)
        instance
      end

      def instantiate_snapshot(attributes, baseline: UNSPECIFIED, persisted: true)
        normalized = normalize_snapshot_attributes(attributes)
        if !@explicit_fields && (!@schema_loaded || @schema_members != normalized.keys)
          bind_schema(normalized.keys)
        end

        resolved_baseline = if baseline.equal?(UNSPECIFIED)
          persisted ? normalized : nil
        elsif baseline.nil?
          nil
        else
          normalize_snapshot_attributes(baseline)
        end

        allocate_record(normalized, baseline: resolved_baseline, persisted: !!persisted)
      end

      def normalize_snapshot_attributes(attributes)
        ValueFreezer.freeze_attributes(attributes.transform_keys(&:to_sym))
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
          mod.define_method(added_key) do
            return @attributes[added_key] if @attributes.key?(added_key)

            raise NoMethodError, "undefined method '#{added_key}' for an instance of #{self.class}"
          end
        end
      end
    end

    attr_reader :members

    def persisted?
      @persisted
    end

    def new_record?
      !@persisted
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
      # History metadata (@baseline, @persisted) is intentionally excluded so
      # value equality depends only on class identity and public attributes.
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
      pairs = @attributes.map { |key, value| "#{key}=#{value.inspect}" }.join(", ")
      pairs.empty? ? "#<#{label}>" : "#<#{label} #{pairs}>"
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

    def initialize_record(attributes, baseline, persisted)
      @attributes = attributes
      @members = @attributes.keys.freeze
      @baseline = baseline
      @persisted = persisted
      freeze
    end
  end
end
