# frozen_string_literal: true

module ValueRecord
  module WriteSupport
    def self.attributes(attributes, kwargs, unspecified)
      return kwargs if attributes.equal?(unspecified)
      raise ArgumentError, "Cannot pass both positional attributes and keyword arguments" unless kwargs.empty?

      attributes
    end

    # PostgreSQL can include the failing row and bind values in the driver exception.
    def self.raise_constraint_violation(error)
      safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
      raise safe, cause: nil
    end
  end
  private_constant :WriteSupport
end
