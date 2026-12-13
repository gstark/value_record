# frozen_string_literal: true

require "value_record/value_freezer"

module ValueRecord
  class Projection
    # SQL aliases must not make a projection look like a writable record.
    RESERVED_READERS = %i[save update destroy delete reload with changes].freeze
    private_constant :RESERVED_READERS

    attr_reader :members

    class << self
      private

      def hydrate_trusted(attributes, members = nil)
        instance = allocate
        instance.send(:initialize_trusted, attributes, members)
        instance
      end
    end

    def initialize(attributes)
      normalized = {}
      attributes.each do |key, value|
        name = key.to_sym
        raise ArgumentError, "duplicate attribute: #{name.inspect}" if normalized.key?(name)

        normalized[name] = value
      end
      @attributes = ValueFreezer.freeze_attributes(normalized)
      @members = @attributes.keys.freeze
      freeze
    end

    def to_h(&block)
      return ValueFreezer.freeze_copy(@attributes.to_h(&block)) if block

      @attributes
    end

    def [](key)
      @attributes[key.to_sym]
    end

    def fetch(key, ...)
      @attributes.fetch(key.to_sym, ...)
    end

    def key?(key)
      @attributes.key?(key.to_sym)
    end
    alias_method :include?, :key?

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
      other.instance_of?(self.class) && ValueEquality.attributes_equal?(@attributes, other.to_h)
    end

    def eql?(other)
      other.instance_of?(self.class) && ValueEquality.attributes_eql?(@attributes, other.to_h)
    end

    def hash
      ValueEquality.attributes_hash(self.class, @attributes)
    end

    def inspect
      pairs = @attributes.map { |key, value| "#{key}=#{value.inspect}" }.join(", ")
      pairs.empty? ? "#<#{self.class}>" : "#<#{self.class} #{pairs}>"
    end
    alias_method :to_s, :inspect

    private

    def initialize_trusted(attributes, members)
      @attributes = attributes
      @members = members || attributes.keys.freeze
      freeze
    end

    def method_missing(name, *args)
      return @attributes[name] if args.empty? && reader?(name)

      super
    end

    def respond_to_missing?(name, include_private = false)
      reader?(name) || super
    end

    def reader?(name)
      @attributes.key?(name) && /\A[[:alpha:]_][[:alnum:]_]*\z/.match?(name) && !RESERVED_READERS.include?(name)
    end
  end
end
