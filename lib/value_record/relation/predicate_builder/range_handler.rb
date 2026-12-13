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
          if value.begin == Float::INFINITY
            if !value.exclude_end? && (value.end == Float::INFINITY || value.end.nil?)
              inf_bind = bind_infinity(attribute, value.begin)
              return inf_bind ? attribute.eq(inf_bind) : attribute.in([])
            end
            return attribute.in([])
          end
          if value.end == -Float::INFINITY
            if !value.exclude_end? && (value.begin == -Float::INFINITY || value.begin.nil?)
              neg_inf_bind = bind_infinity(attribute, value.end)
              return neg_inf_bind ? attribute.eq(neg_inf_bind) : attribute.in([])
            end
            return attribute.in([])
          end

          if value.begin == -Float::INFINITY && value.end.nil?
            neg_inf_bind = bind_infinity(attribute, value.begin)
            return attribute.gteq(neg_inf_bind) if neg_inf_bind
          end

          lower = bound(attribute, value.begin)
          if value.end == Float::INFINITY
            upper = bind_infinity(attribute, value.end)
            if upper
              if value.exclude_end?
                return lower.equal?(nil) ? attribute.lt(upper) : attribute.gteq(lower).and(attribute.lt(upper))
              elsif value.begin == -Float::INFINITY
                neg_inf_bind = bind_infinity(attribute, value.begin)
                return neg_inf_bind ? Arel::Nodes::Between.new(attribute, Arel::Nodes::And.new([neg_inf_bind, upper])) : attribute.lteq(upper)
              elsif lower.equal?(nil)
                return attribute.lteq(upper)
              else
                return Arel::Nodes::Between.new(attribute, Arel::Nodes::And.new([lower, upper]))
              end
            end
          end

          upper = bound(attribute, value.end)
          attribute.between(RangeWithBinds.new(lower, upper, value.exclude_end?))
        end

        private

        def bind_infinity(attribute, value)
          @predicate_builder.build_bind_attribute(attribute.name, value)
        rescue Types::CastError
          return nil if value.is_a?(Float)

          fallback = (value == Float::INFINITY) ? Float::INFINITY : -Float::INFINITY
          begin
            @predicate_builder.build_bind_attribute(attribute.name, fallback)
          rescue Types::CastError
            nil
          end
        end

        def bound(attribute, value)
          return if value.nil? || (value.respond_to?(:infinite?) && value.infinite?)

          @predicate_builder.build_bind_attribute(attribute.name, value)
        end
      end
    end
  end
end
