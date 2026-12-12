# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/visitors.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, excluded non-PostgreSQL visitors, and ordered requires alphabetically.

require "value_record/arel/visitors/postgresql"
require "value_record/arel/visitors/to_sql"
require "value_record/arel/visitors/visitor"

module ValueRecord
  module Arel
    module Visitors
    end
  end
end
