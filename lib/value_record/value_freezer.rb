# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  class CyclicValueError < Error
  end

  module ValueFreezer
    COMPOSITE = Object.new.freeze
    private_constant :COMPOSITE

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
        if value.instance_of?(String)
          value.frozen? ? value : value.dup.freeze
        else
          COMPOSITE
        end
      when Time
        if value.instance_of?(Time)
          value.frozen? ? value : value.dup.freeze
        else
          COMPOSITE
        end
      else
        if defined?(::Date) && value.instance_of?(::Date)
          value.frozen? ? value : value.dup.freeze
        elsif defined?(::BigDecimal) && value.instance_of?(::BigDecimal)
          value.frozen? ? value : value.dup.freeze
        elsif defined?(Record) && value.is_a?(Record)
          value
        elsif defined?(Types::Codec) && value.is_a?(Types::Codec) && value.frozen?
          value
        elsif defined?(Types::ArrayCodec::DimensionalArray) && value.is_a?(Types::ArrayCodec::DimensionalArray) && value.frozen?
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
        when IO, Mutex, Thread, Fiber, Proc, Method, UnboundMethod, Binding
          raise TypeError, "unsupported record value: #{value.class}"
        when Array
          if defined?(Types::ArrayCodec::DimensionalArray) && value.is_a?(Types::ArrayCodec::DimensionalArray) && value.frozen?
            return value
          end

          visit(value) { value.map { |item| copy(item, depth + 1) }.freeze }
        when Hash
          visit(value) do
            copied = {}
            copied.compare_by_identity if value.compare_by_identity?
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
          return value if defined?(Record) && value.is_a?(Record)
          return value if defined?(Types::Codec) && value.is_a?(Types::Codec) && value.frozen?
          if defined?(::Set) && value.is_a?(::Set)
            return visit(value) { ::Set.new(value) { |item| copy(item, depth + 1) }.freeze }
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
        ivars = value.instance_variables
        return value.frozen? ? value : value.dup.freeze if ivars.empty?

        visit(value) do
          copied = value.dup
          ivars.each do |ivar|
            copied.instance_variable_set(ivar, copy(value.instance_variable_get(ivar), depth))
          end
          copied.freeze
        end
      end

      def copy_struct(value, depth)
        result = value.dup
        value.each_pair { |name, item| result[name] = copy(item, depth) }
        value.instance_variables.each do |ivar|
          result.instance_variable_set(ivar, copy(value.instance_variable_get(ivar), depth))
        end
        result.freeze
      end

      def copy_data(value, depth)
        members = value.to_h
        copies = members.transform_values { |item| copy(item, depth) }
        return value if members.all? { |key, item| item.equal?(copies[key]) }

        value.with(**copies)
      end
    end
    private_constant :Copier
  end
end
