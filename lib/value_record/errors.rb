# frozen_string_literal: true

module ValueRecord
  class Error < StandardError
  end

  class ConfigurationError < Error
  end

  class ConnectionError < Error
  end

  class ConnectionTimeoutError < ConnectionError
  end

  class ConnectionClosedError < ConnectionError
  end

  class Rollback < Error
  end

  class TransactionError < Error
  end

  class StatementError < Error
    attr_reader :sqlstate, :constraint_name

    def initialize(message = nil, sqlstate: nil, constraint_name: nil)
      @sqlstate = sqlstate
      @constraint_name = constraint_name
      super(message)
    end
  end

  class ConstraintViolation < StatementError
  end

  class UniqueViolation < ConstraintViolation
  end

  class NotNullViolation < ConstraintViolation
  end

  class ForeignKeyViolation < ConstraintViolation
  end

  class CheckViolation < ConstraintViolation
  end

  class SerializationFailure < StatementError
  end

  class DeadlockDetected < StatementError
  end

  class QueryCanceled < StatementError
  end

  class InvalidStatementError < StatementError
  end

  class RecordNotFound < Error
    attr_reader :model, :primary_key, :id

    def initialize(message = nil, model: nil, primary_key: nil, id: nil)
      @model = model
      @primary_key = primary_key
      @id = id
      super(message)
    end
  end

  class StaleRecordError < Error
    attr_reader :model, :primary_key, :locking_column

    def initialize(message = nil, model: nil, primary_key: nil, locking_column: nil)
      @model = model
      @primary_key = primary_key
      @locking_column = locking_column
      super(message)
    end
  end

  class MissingPrimaryKeyError < Error
  end
end
