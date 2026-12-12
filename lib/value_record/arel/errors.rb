# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/errors.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, rooted ArelError at ValueRecord::Error, and added VisitorError.

require "value_record/errors"

module ValueRecord
  module Arel
    class ArelError < ValueRecord::Error
    end

    class EmptyJoinError < ArelError
    end

    class VisitorError < ArelError
    end

    class BindError < ArelError
      def initialize(message, sql = nil)
        if sql
          super("#{message} in: #{sql.inspect}")
        else
          super(message)
        end
      end
    end
  end
end
