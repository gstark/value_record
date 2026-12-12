# frozen_string_literal: true

require "value_record/types/errors"

module ValueRecord
  module Types
    class Registry
      def initialize(codecs = {})
        raise ArgumentError, "Expected frozen codecs" unless codecs.values.all?(&:frozen?)

        @codecs = codecs.dup.freeze
        freeze
      end

      def register(codec:, type_name: codec.type_name, oid: nil)
        keys = Array(type_name).map(&:to_s) + Array(oid)
        self.class.new(@codecs.merge(keys.to_h { |key| [key, codec] }))
      end
      alias_method :with, :register

      def resolve_or_nil(key = nil, type_name: key, oid: nil)
        @codecs[oid] || @codecs[type_name.is_a?(Symbol) ? type_name.to_s : type_name]
      end

      def resolve!(key = nil, type_name: key, oid: nil)
        if type_name.is_a?(Integer)
          oid = type_name
          type_name = nil
        end
        resolve_or_nil(type_name:, oid:) || raise(UnknownTypeError.new(type_name:, oid:))
      end

      def for_column(column)
        resolve!(type_name: column.type_name, oid: column.oid)
      end
    end
  end
end
