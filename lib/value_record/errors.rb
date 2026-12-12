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
  end
end
