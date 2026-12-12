# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/collectors/plain_string.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

module ValueRecord
  module Arel
    module Collectors
      class PlainString
        def initialize
          @str = +""
        end

        def value
          @str
        end

        def <<(str)
          @str << str
          self
        end
      end
    end
  end
end
