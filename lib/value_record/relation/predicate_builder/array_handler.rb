# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/array_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Use typed ValueRecord binds and preserve PostgreSQL array equality.

module ValueRecord
  class Relation
    class PredicateBuilder
      class ArrayHandler
        def initialize(predicate_builder)
          @predicate_builder = predicate_builder
        end

        def call(attribute, value)
          codec = @predicate_builder.column_codec(attribute.name)
          if codec.is_a?(Types::ArrayCodec)
            return attribute.eq(@predicate_builder.build_bind_attribute(attribute.name, value))
          end
          return attribute.in([]) if value.empty?
          if value.any?(Array)
            raise Types::CastError.new(type_name: codec.type_name, field: attribute.name.to_sym)
          end

          values = value.compact
          return attribute.eq(nil) if values.empty?

          binds = values.map { |item| @predicate_builder.build_bind_attribute(attribute.name, item) }
          predicate = (binds.length == 1) ? attribute.eq(binds.first) : attribute.in(binds)
          (values.length == value.length) ? predicate : predicate.or(attribute.eq(nil))
        end
      end
    end
  end
end
