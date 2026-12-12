# frozen_string_literal: true

require "value_record/arel"

module ValueRecord
  class SqlExpressionError < ArgumentError
  end

  # Supply trusted SQL only. Pass all external values as binds.
  # Each ? or :name outside quoted text and comments takes one parameter.
  # Repeated names bind again. Use IN (?, ?) for a list or ANY(?) with
  # an Arel::BindValue and an array codec for one PostgreSQL array.
  # Use jsonb_exists(data, ?) for key tests because ? always denotes a bind.
  class SqlExpression < Arel::Nodes::BoundSqlLiteral
    def initialize(sql, *positional_binds, **named_binds)
      super(sql, positional_binds, named_binds)
    rescue Arel::BindError => error
      raise SqlExpressionError, error.message
    end
  end
end
