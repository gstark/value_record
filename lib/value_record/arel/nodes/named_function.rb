# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/named_function.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel.

require "value_record/arel/nodes/function"

module ValueRecord
  module Arel
    module Nodes
      class NamedFunction < Function
        attr_accessor :name

        def initialize(name, expr)
          super(expr)
          @name = name
        end

        def initialize_copy(other)
          super
          @name = @name.clone if @name
        end

        def hash
          [super, @name].hash
        end

        def eql?(other)
          super && @name == other.name
        end
        alias_method :==, :eql?
      end
    end
  end
end
