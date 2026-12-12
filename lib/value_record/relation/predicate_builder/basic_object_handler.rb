# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/basic_object_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Scoped to ValueRecord::Relation and skipped bind creation for SQL NULL.

module ValueRecord
  class Relation
    class PredicateBuilder
      class BasicObjectHandler
        def initialize(predicate_builder)
          @predicate_builder = predicate_builder
        end

        def call(attribute, value)
          return @predicate_builder.nil_equality_for(attribute) if value.nil?

          bind = @predicate_builder.build_bind_attribute(attribute.name, value)
          Arel::Nodes::Equality.new(attribute, bind).freeze
        end
      end
    end
  end
end
