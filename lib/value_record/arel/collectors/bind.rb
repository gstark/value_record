# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/collectors/bind.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and initialized retryable to true by default.

module ValueRecord
  module Arel
    module Collectors
      class Bind
        attr_accessor :retryable

        def initialize
          @binds = []
          @retryable = true
        end

        def <<(_str)
          self
        end

        def add_bind(bind, &)
          @binds << bind
          self
        end

        def add_binds(binds, proc_for_binds = nil, &)
          @binds.concat(proc_for_binds ? binds.map(&proc_for_binds) : binds)
          self
        end

        def value
          @binds
        end
      end
    end
  end
end
