# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/visitors/visitor.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, normalized ValueRecord::Arel:: class names to visit_Arel_*, isolated external ::Arel classes, and raised Visitors::UnsupportedVisitError on unknown nodes.

require "value_record/arel/errors"

module ValueRecord
  module Arel
    module Visitors
      class UnsupportedVisitError < VisitorError
        def initialize(object)
          type_name = object.class.name || object.class.inspect
          super("Unsupported argument type: #{type_name}. Construct a ValueRecord::Arel node instead.")
        end
      end

      class Visitor
        def initialize
          @dispatch = get_dispatch_cache
        end

        def accept(object, collector = nil)
          visit(object, collector)
        end

        def self.dispatch_cache
          @dispatch_cache ||= Hash.new do |hash, klass|
            name = klass.name
            hash[klass] = if name.nil?
              :visit_
            elsif name.start_with?("ValueRecord::")
              :"visit_#{name.delete_prefix("ValueRecord::").gsub("::", "_")}"
            elsif name.start_with?("Arel::")
              # Prevent foreign Rails ::Arel nodes from colliding with local visit_Arel_* handlers.
              :visit_unsupported_external_arel
            else
              :"visit_#{name.gsub("::", "_")}"
            end
          end.compare_by_identity
        end

        private

        attr_reader :dispatch

        def get_dispatch_cache
          self.class.dispatch_cache
        end

        def visit(object, collector = nil)
          dispatch_method = dispatch[object.class]
          if collector
            send(dispatch_method, object, collector)
          else
            send(dispatch_method, object)
          end
        rescue NoMethodError => e
          raise e if respond_to?(dispatch_method, true)

          superklass = object.class.ancestors.find do |klass|
            respond_to?(dispatch[klass], true)
          end
          raise UnsupportedVisitError.new(object) unless superklass

          dispatch[object.class] = dispatch[superklass]
          retry
        end
      end
    end
  end
end
