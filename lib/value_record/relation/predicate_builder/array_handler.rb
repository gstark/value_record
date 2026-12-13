# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/active_record/relation/predicate_builder/array_handler.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Use typed ValueRecord binds, preserve PostgreSQL array equality, and split nil-coerced elements into IS NULL.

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
          if value.any?(Array) && !codec.is_a?(Types::JsonCodec)
            type_name = codec.respond_to?(:type_name) ? codec.type_name : :unknown
            raise Types::CastError.new(type_name:, field: field_name)
          end

          has_nil = false
          binds = []
          value.each do |item|
            if item.nil?
              has_nil = true
              next
            end

            bind = @predicate_builder.build_bind_attribute_with_codec(field_name, item, codec)
            if nil_bind?(bind)
              has_nil = true
            else
              binds << bind
            end
          end

          return @predicate_builder.nil_equality_for(attribute) if binds.empty?

          binds.freeze
          predicate = (binds.length == 1) ? Arel::Nodes::Equality.new(attribute, binds.first).freeze : Arel::Nodes::In.new(attribute, binds).freeze
          return predicate unless has_nil

          Arel::Nodes::Grouping.new(
            Arel::Nodes::Or.new([predicate, @predicate_builder.nil_equality_for(attribute)].freeze).freeze
          ).freeze
        end

        private

        # Elements that cast or serialize to NULL cannot stay inside IN / NOT IN,
        # because SQL three-valued logic drops NULL rows on IN and matches 0 rows on NOT IN.
        def nil_bind?(bind)
          return false if bind.respond_to?(:unboundable?) && bind.unboundable?

          bind_value = bind.value
          return true if bind_value.nil?
          return true if bind_value.respond_to?(:value) && bind_value.value.nil?
          return false if bind_value.respond_to?(:type) && Types.trusted_builtin_codec?(bind_value.type)

          bind_value.respond_to?(:value_for_database) && bind_value.value_for_database.nil?
        end
      end
    end
  end
end
