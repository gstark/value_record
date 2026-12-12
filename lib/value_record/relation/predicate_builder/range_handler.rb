# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/range_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Use ValueRecord codecs for finite bounds and keep open bounds out of SQL binds.

module ValueRecord
  class Relation
    class PredicateBuilder
      class RangeHandler
        RangeWithBinds = Struct.new(:begin, :end, :exclude_end?)
        private_constant :RangeWithBinds

        def initialize(predicate_builder)
          @predicate_builder = predicate_builder
        end

        def call(attribute, value)
          return attribute.in([]) if value.begin == Float::INFINITY || value.end == -Float::INFINITY

          lower = bound(attribute, value.begin)
          upper = bound(attribute, value.end)
          attribute.between(RangeWithBinds.new(lower, upper, value.exclude_end?))
        end

        private

        def bound(attribute, value)
          return if value.nil? || (value.respond_to?(:infinite?) && value.infinite?)

          @predicate_builder.build_bind_attribute(attribute.name, value)
        end
      end
    end
  end
end
