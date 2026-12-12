# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/collectors/sql_string.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and initialized retryable to true by default.

require "value_record/arel/collectors/plain_string"

module ValueRecord
  module Arel
    module Collectors
      class SQLString < PlainString
        attr_accessor :preparable, :retryable

        def initialize(*)
          super
          @bind_index = 1
          @preparable = nil
          @retryable = true
        end

        def add_bind(_bind, &)
          self << yield(@bind_index)
          @bind_index += 1
          self
        end

        def add_binds(binds, _proc_for_binds = nil, &block)
          start = @bind_index
          @bind_index += binds.size
          self << (start...@bind_index).map(&block).join(", ")
          self
        end
      end
    end
  end
end
