# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  module Types
    class TypeError < ValueRecord::Error
    end

    class UnknownTypeError < TypeError
      attr_reader :type_name, :oid

      def initialize(type_name: nil, oid: nil)
        @type_name = type_name
        @oid = oid
        details = [type_name, ("OID #{oid}" if oid)].compact.join(" ")
        super("Unknown PostgreSQL type #{details}")
      end
    end

    class CastError < TypeError
      attr_reader :field, :type_name

      def initialize(type_name:, field: nil)
        @type_name = type_name
        @field = field
        super(field ? "Expected #{type_name} for field #{field}" : "Expected #{type_name}")
      end
    end

    class RangeError < CastError
    end
  end
end
