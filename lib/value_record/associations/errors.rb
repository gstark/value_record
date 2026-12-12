# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  module Associations
    class AssociationError < Error
    end

    class InvalidAssociationError < AssociationError
    end

    class TargetClassNotFoundError < AssociationError
    end
  end
end
