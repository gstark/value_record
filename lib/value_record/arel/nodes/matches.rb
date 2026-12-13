# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/matches.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and included escape/case_sensitive in equality and hashing.

require "value_record/arel/nodes/binary"

module ValueRecord
  module Arel
    module Nodes
      class Matches < Binary
        attr_reader :escape
        attr_accessor :case_sensitive

        def initialize(left, right, escape = nil, case_sensitive = false)
          super(left, right)
          @escape = escape && Nodes.build_quoted(escape)
          @case_sensitive = case_sensitive
        end

        def initialize_copy(other)
          super
          @escape = @escape.clone if @escape
        end

        def hash
          [super, @escape, @case_sensitive].hash
        end

        def eql?(other)
          super &&
            @escape == other.escape &&
            @case_sensitive == other.case_sensitive
        end
        alias_method :==, :eql?
      end

      class DoesNotMatch < Matches
      end
    end
  end
end
