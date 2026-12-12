# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/attributes/attribute.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and replaced Struct inheritance with a plain Ruby class.

require "value_record/arel/alias_predication"
require "value_record/arel/expressions"
require "value_record/arel/order_predications"
require "value_record/arel/predications"

module ValueRecord
  module Arel
    module Attributes
      class Attribute
        include AliasPredication
        include Expressions
        include OrderPredications
        include Predications

        attr_accessor :relation, :name

        def initialize(relation, name)
          @relation = relation
          @name = name
        end

        def type_caster
          relation.type_for_attribute(name)
        end

        def lower
          relation.lower(self)
        end

        def type_cast_for_database(value)
          relation.type_cast_for_database(name, value)
        end

        def able_to_type_cast?
          relation.respond_to?(:able_to_type_cast?) && relation.able_to_type_cast?
        end

        def hash
          [self.class, @relation, @name].hash
        end

        def eql?(other)
          self.class == other.class &&
            @relation == other.relation &&
            @name == other.name
        end
        alias_method :==, :eql?
      end
    end

    Attribute = Attributes::Attribute
  end
end
