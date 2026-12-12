# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/table_alias.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and omitted CTE conversion helper for minimal query tree.

require "value_record/arel/attributes/attribute"
require "value_record/arel/nodes/binary"

module ValueRecord
  module Arel
    module Nodes
      class TableAlias < Binary
        alias_method :name, :right
        alias_method :relation, :left
        alias_method :table_alias, :name

        def [](name)
          if relation.is_a?(Table)
            relation[name, self]
          else
            name = name.name if name.is_a?(Symbol)
            Attributes::Attribute.new(self, name)
          end
        end

        def table_name
          relation.respond_to?(:name) ? relation.name : name
        end

        def type_cast_for_database(attr_name, value)
          relation.type_cast_for_database(attr_name, value)
        end

        def type_for_attribute(name)
          relation.type_for_attribute(name)
        end

        def able_to_type_cast?
          relation.respond_to?(:able_to_type_cast?) && relation.able_to_type_cast?
        end
      end
    end
  end
end
