# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/array_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Use typed ValueRecord binds and preserve PostgreSQL array equality.

module ValueRecord
  class Relation
    class PredicateBuilder
      class ArrayHandler
        EMPTY_ARRAY = [].freeze
        private_constant :EMPTY_ARRAY

        def initialize(predicate_builder)
          @predicate_builder = predicate_builder
        end

        def call(attribute, value)
          codec = @predicate_builder.column_codec(attribute.name)
          field_name = attribute.name.to_sym
          if Types.array_codec?(codec)
            bind = @predicate_builder.build_bind_attribute_with_codec(field_name, value, codec)
            return Arel::Nodes::Equality.new(attribute, bind).freeze
          end
          return Arel::Nodes::In.new(attribute, EMPTY_ARRAY).freeze if value.empty?
          if value.any?(Array)
            type_name = codec.respond_to?(:type_name) ? codec.type_name : :unknown
            raise Types::CastError.new(type_name:, field: field_name)
          end

          values = value.compact
          return @predicate_builder.nil_equality_for(attribute) if values.empty?

          binds = values.map do |item|
            @predicate_builder.build_bind_attribute_with_codec(field_name, item, codec)
          end.freeze
          predicate = (binds.length == 1) ? Arel::Nodes::Equality.new(attribute, binds.first).freeze : Arel::Nodes::In.new(attribute, binds).freeze
          (values.length == value.length) ? predicate : predicate.or(@predicate_builder.nil_equality_for(attribute))
        end
      end
    end
  end
end
