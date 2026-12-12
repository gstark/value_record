# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  class CyclicValueError < Error
  end

  module ValueFreezer
    def self.freeze_attributes(attributes)
      unless attributes.is_a?(Hash) && attributes.each_key.all?(Symbol)
        raise ArgumentError, "expected a Hash with Symbol keys"
      end

      freeze_copy(attributes)
    end

    def self.freeze_copy(value)
      Copier.new.copy(value)
    end

    class Copier
      def initialize
        @visiting = {}.compare_by_identity
      end

      def copy(value)
        case value
        when nil, true, false, Integer, Float, Symbol, Rational, Complex
          value
        when IO, Mutex, Thread, Fiber, Proc, Method, UnboundMethod, Binding
          raise TypeError, "unsupported record value: #{value.class}"
        when Array
          visit(value) { value.map { |item| copy(item) }.freeze }
        when Hash
          visit(value) { value.to_h { |key, item| [copy(key), copy(item)] }.freeze }
        when Range
          visit(value) { Range.new(copy(value.begin), copy(value.end), value.exclude_end?).freeze }
        when Struct
          visit(value) { copy_struct(value) }
        when ::Data
          visit(value) { copy_data(value) }
        else
          return value if defined?(Record) && value.is_a?(Record)
          if defined?(::Set) && value.is_a?(::Set)
            return visit(value) { ::Set.new(value) { |item| copy(item) }.freeze }
          end

          value.frozen? ? value : value.dup.freeze
        end
      end

      private

      def visit(value)
        if @visiting.key?(value)
          raise CyclicValueError, "cyclic record value involving #{value.class}"
        end

        # Only ancestors on the current path form cycles. Siblings can share a value.
        @visiting[value] = true
        begin
          yield
        ensure
          @visiting.delete(value)
        end
      end

      def copy_struct(value)
        result = value.dup
        value.each_pair { |name, item| result[name] = copy(item) }
        result.freeze
      end

      def copy_data(value)
        members = value.to_h
        copies = members.transform_values { |item| copy(item) }
        return value if members.all? { |key, item| item.equal?(copies[key]) }

        value.with(**copies)
      end
    end
    private_constant :Copier
  end
end
