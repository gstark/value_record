# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/order_predications.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

module ValueRecord
  module Arel
    module OrderPredications
      def asc
        Nodes::Ascending.new(self)
      end

      def desc
        Nodes::Descending.new(self)
      end
    end
  end
end
