# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  module Schema
    class SchemaError < ValueRecord::Error
    end

    class TableNotFoundError < SchemaError
    end

    class CompositePrimaryKeyError < SchemaError
    end

    class InvalidPrimaryKeyError < SchemaError
    end
  end
end
