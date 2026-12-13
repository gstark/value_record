# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  class CyclicValueError < Error
  end

  module ValueFreezer
    COMPOSITE = Object.new.freeze
    INSTANCE_VARIABLES = Kernel.instance_method(:instance_variables)
    HASH_DEFAULT = Hash.instance_method(:default)
    HASH_DEFAULT_PROC = Hash.instance_method(:default_proc)
    HASH_COMPARE_BY_IDENTITY = Hash.instance_method(:compare_by_identity?)
    private_constant :COMPOSITE, :INSTANCE_VARIABLES, :HASH_DEFAULT, :HASH_DEFAULT_PROC, :HASH_COMPARE_BY_IDENTITY

    def self.freeze_attributes(attributes)
      unless attributes.is_a?(Hash)
        raise ArgumentError, "expected a Hash with Symbol keys"
      end

      result = {}
      copier = nil
      attributes.each do |key, value|
        unless key.is_a?(Symbol)
          raise ArgumentError, "expected a Hash with Symbol keys"
        end

        copied = fast_freeze_leaf(value)
        if copied.equal?(COMPOSITE)
          copier ||= Copier.new(attributes)
          copied = copier.copy(value)
        end
        result[key] = copied
      end
      result.freeze
    end

    def self.freeze_copy(value)
      copied = fast_freeze_leaf(value)
      return copied unless copied.equal?(COMPOSITE)

      Copier.new.copy(value)
    end

    def self.fast_freeze_leaf(value)
      case value
      when nil, true, false, Integer, Float, Symbol, Rational, Complex
        value
      when String
        if value.instance_of?(String) && INSTANCE_VARIABLES.bind_call(value).empty?
          value.frozen? ? value : value.dup.freeze
        else
          COMPOSITE
        end
      when Time
        if value.instance_of?(Time) && INSTANCE_VARIABLES.bind_call(value).empty?
          value.frozen? ? value : value.dup.freeze
        else
          COMPOSITE
        end
      else
        if defined?(::Date) && value.instance_of?(::Date) && INSTANCE_VARIABLES.bind_call(value).empty?
          value.frozen? ? value : value.dup.freeze
        elsif defined?(::BigDecimal) && value.instance_of?(::BigDecimal)
          value.frozen? ? value : value.dup.freeze
        elsif defined?(Record) && value.is_a?(Record) && value.frozen?
          value
        elsif defined?(Types::Codec) && value.is_a?(Types::Codec) && value.frozen?
          value
        elsif defined?(Types::ArrayCodec) && Types::ArrayCodec.dimensional_array?(value) && value.frozen?
          value
        else
          COMPOSITE
        end
      end
    end
    private_class_method :fast_freeze_leaf

    class Copier
      MAX_DEPTH = 512
      private_constant :MAX_DEPTH

      def initialize(root = nil)
        @visiting = {}.compare_by_identity
        @memo = {}.compare_by_identity
        @visiting[root] = true unless root.nil?
      end

      def copy(value, depth = 0)
        if depth > MAX_DEPTH
          raise Error, "record value nesting depth exceeds maximum (#{MAX_DEPTH})"
        end

        case value
        when nil, true, false, Integer, Float, Symbol, Rational, Complex
          value
        when Module, IO, Mutex, Thread, Fiber, Proc, Method, UnboundMethod, Binding
          raise TypeError, "unsupported record value: #{value.class}"
        when Array
          if defined?(Types::ArrayCodec) && Types::ArrayCodec.dimensional_array?(value) && value.frozen?
            return value
          end

          visit(value) { value.map { |item| copy(item, depth + 1) }.freeze }
        when Hash
          visit(value) do
            copied = {}
            if (default_proc = HASH_DEFAULT_PROC.bind_call(value))
              copied.default_proc = default_proc.dup.freeze
            else
              default = HASH_DEFAULT.bind_call(value)
              copied.default = copy(default, depth + 1) unless default.nil?
            end
            copied.compare_by_identity if HASH_COMPARE_BY_IDENTITY.bind_call(value)
            value.each { |key, item| copied[copy(key, depth + 1)] = copy(item, depth + 1) }
            copied.freeze
          end
        when Range
          visit(value) { Range.new(copy(value.begin, depth + 1), copy(value.end, depth + 1), value.exclude_end?).freeze }
        when Struct
          visit(value) { copy_struct(value, depth + 1) }
        when ::Data
          visit(value) { copy_data(value, depth + 1) }
        else
          return value if defined?(Record) && value.is_a?(Record) && value.frozen?
          return value if defined?(Types::Codec) && value.is_a?(Types::Codec) && value.frozen?
          if defined?(::Set) && value.is_a?(::Set)
            return visit(value) do
              result = ::Set.new
              result.compare_by_identity if ::Set.instance_method(:compare_by_identity?).bind_call(value)
              value.each { |item| result.add(copy(item, depth + 1)) }
              result.freeze
            end
          end

          copy_object(value, depth + 1)
        end
      end

      private

      def visit(value)
        return @memo[value] if @memo.key?(value)
        if @visiting.key?(value)
          raise CyclicValueError, "cyclic record value involving #{value.class}"
        end

        # Only ancestors on the current path form cycles. Siblings share the memoized frozen copy.
        @visiting[value] = true
        begin
          result = yield
        ensure
          @visiting.delete(value)
        end
        @memo[value] = result
      end

      def copy_object(value, depth)
        ivars = INSTANCE_VARIABLES.bind_call(value)
        return value.frozen? ? value : value.dup.freeze if ivars.empty? && !value.is_a?(Exception)

        visit(value) do
          copied = value.dup
          if value.is_a?(Exception)
            # The message and backtrace live outside Ruby ivars. A frozen receiver
            # must be duplicated before Exception#exception can replace its message.
            copied = copied.exception(copy(value.message, depth))
            copied.set_backtrace(copy(value.backtrace, depth)) if value.backtrace
          end
          copy_ivars(value, copied, depth, ivars)
          Kernel.instance_method(:freeze).bind_call(copied)
        end
      end

      def copy_struct(value, depth)
        # Struct readers can hide even Kernel methods such as dup and freeze.
        result = Kernel.instance_method(:dup).bind_call(value)
        writer = Struct.instance_method(:[]=)
        Struct.instance_method(:each_pair).bind_call(value) do |name, item|
          writer.bind_call(result, name, copy(item, depth))
        end
        copy_ivars(value, result, depth)
        Kernel.instance_method(:freeze).bind_call(result)
      end

      def copy_ivars(value, result, depth, ivars = INSTANCE_VARIABLES.bind_call(value))
        ivars.each do |ivar|
          item = Kernel.instance_method(:instance_variable_get).bind_call(value, ivar)
          Kernel.instance_method(:instance_variable_set).bind_call(result, ivar, copy(item, depth))
        end
      end

      def copy_data(value, depth)
        members = ::Data.instance_method(:to_h).bind_call(value)
        copies = members.transform_values { |item| copy(item, depth) }
        ivars = INSTANCE_VARIABLES.bind_call(value)
        return value if ivars.empty? && members.all? { |key, item| item.equal?(copies[key]) }

        # Data#with runs the custom initializer again on already initialized members.
        klass = Kernel.instance_method(:class).bind_call(value)
        result = Class.instance_method(:allocate).bind_call(klass)
        copy_ivars(value, result, depth, ivars)
        ::Data.instance_method(:initialize).bind_call(result, **copies)
        result
      end
    end
    private_constant :Copier
  end

  module ValueEquality
    OBJECT_CLASS = Kernel.instance_method(:class)
    OBJECT_ID = BasicObject.instance_method(:__id__)
    HASH_IDENTITY = Hash.instance_method(:compare_by_identity?)
    NAN_HASH_TAG = :__vr_nan
    private_constant :OBJECT_CLASS, :OBJECT_ID, :HASH_IDENTITY, :NAN_HASH_TAG

    def self.nan?(value)
      (value.is_a?(Float) && value.nan?) ||
        (defined?(::BigDecimal) && value.is_a?(::BigDecimal) && value.nan?)
    end

    def self.eql?(left, right)
      return true if left.equal?(right)
      return false unless left.instance_of?(OBJECT_CLASS.bind_call(right))
      return true if nan?(left) && nan?(right)

      if left.is_a?(Float) && left.zero? && right.zero?
        return (1.0 / left).negative? == (1.0 / right).negative?
      end
      if defined?(::BigDecimal) && left.is_a?(::BigDecimal) && left.zero? && right.zero?
        return left.sign == right.sign
      end

      if left.is_a?(Array)
        if defined?(Types::ArrayCodec) && Types::ArrayCodec.dimensional_array?(left) &&
            (Types::ArrayCodec.pg_dimensions(left) != Types::ArrayCodec.pg_dimensions(right) ||
              Types::ArrayCodec.pg_lower_bounds(left) != Types::ArrayCodec.pg_lower_bounds(right))
          return false
        end
        return false unless left.length == right.length

        i = 0
        len = left.length
        while i < len
          return false unless eql?(left[i], right[i])
          i += 1
        end
        return true
      end

      if left.is_a?(Hash)
        return false unless left.size == right.size
        return false unless HASH_IDENTITY.bind_call(left) == HASH_IDENTITY.bind_call(right)

        return left.all? { |k, v| right.key?(k) && eql?(v, right[k]) }
      end

      left.eql?(right)
    end

    def self.equal?(left, right)
      return true if left.equal?(right)
      return true if nan?(left) && nan?(right)

      if left.is_a?(Array) && right.is_a?(Array)
        return false unless left.length == right.length

        i = 0
        len = left.length
        while i < len
          return false unless equal?(left[i], right[i])
          i += 1
        end
        return true
      end

      if left.is_a?(Hash) && right.is_a?(Hash)
        return false unless left.size == right.size
        return false unless HASH_IDENTITY.bind_call(left) == HASH_IDENTITY.bind_call(right)

        return left.all? { |k, v| right.key?(k) && equal?(v, right[k]) }
      end

      left == right
    end

    def self.hash_value(value)
      return [OBJECT_CLASS.bind_call(value), NAN_HASH_TAG].hash if nan?(value)

      if (value.is_a?(Float) && value.zero? && (1.0 / value).negative?) ||
          (defined?(::BigDecimal) && value.is_a?(::BigDecimal) && value.zero? && value.sign < 0)
        return [OBJECT_CLASS.bind_call(value), :negative_zero].hash
      end

      if value.is_a?(Array)
        dims = nil
        lower_bounds = nil
        if defined?(Types::ArrayCodec) && Types::ArrayCodec.dimensional_array?(value)
          dims = Types::ArrayCodec.pg_dimensions(value)
          lower_bounds = Types::ArrayCodec.pg_lower_bounds(value)
        end
        acc = [OBJECT_CLASS.bind_call(value), dims, lower_bounds, value.length].hash
        i = 0
        len = value.length
        while i < len
          acc = [acc, hash_value(value[i])].hash
          i += 1
        end
        return acc
      end

      if value.is_a?(Hash)
        identity = HASH_IDENTITY.bind_call(value)
        acc = [OBJECT_CLASS.bind_call(value), value.size, identity].hash
        value.each do |k, v|
          # Ordinary hashes treat both Float zeros alike. Identity hashes ignore key.hash.
          key = identity ? OBJECT_ID.bind_call(k) : k
          acc ^= [key, hash_value(v)].hash
        end
        return acc
      end

      value.hash
    end

    def self.attributes_eql?(left, right)
      return true if left.equal?(right)
      return false unless left.size == right.size

      left.all? { |key, val| right.key?(key) && eql?(val, right[key]) }
    end

    def self.attributes_equal?(left, right)
      return true if left.equal?(right)
      return false unless left.size == right.size

      left.all? { |key, val| right.key?(key) && equal?(val, right[key]) }
    end

    def self.attributes_hash(klass, attributes)
      [klass, hash_value(attributes)].hash
    end
  end

  module ValueMethods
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

    def hash
      ValueEquality.attributes_hash(self.class, @attributes)
    end
  end
  private_constant :ValueMethods
end
