# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/select_core.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and deep-cloned core collections and set_quantifier in initialize_copy.

require "value_record/arel/nodes/join_source"
require "value_record/arel/nodes/node"

module ValueRecord
  module Arel
    module Nodes
      class SelectCore < Node
        attr_accessor :projections, :wheres, :groups, :windows, :comment
        attr_accessor :havings, :source, :set_quantifier, :optimizer_hints

        def initialize(relation = nil)
          super()
          @source = JoinSource.new(relation)
          @set_quantifier = nil
          @optimizer_hints = nil
          @projections = []
          @wheres = []
          @groups = []
          @havings = []
          @windows = []
          @comment = nil
        end

        def from
          @source.left
        end

        def from=(value)
          @source.left = value
        end

        alias_method :froms=, :from=
        alias_method :froms, :from

        def initialize_copy(other)
          super
          @source = @source&.clone
          @set_quantifier = @set_quantifier&.clone
          @optimizer_hints = @optimizer_hints&.clone
          @projections = @projections.map(&:clone)
          @wheres = @wheres.map(&:clone)
          @groups = @groups.map(&:clone)
          @havings = @havings.map(&:clone)
          @windows = @windows.map(&:clone)
          @comment = @comment&.clone
        end

        def hash
          [
            @source, @set_quantifier, @projections, @optimizer_hints,
            @wheres, @groups, @havings, @windows, @comment
          ].hash
        end

        def eql?(other)
          self.class == other.class &&
            @source == other.source &&
            @set_quantifier == other.set_quantifier &&
            @optimizer_hints == other.optimizer_hints &&
            @projections == other.projections &&
            @wheres == other.wheres &&
            @groups == other.groups &&
            @havings == other.havings &&
            @windows == other.windows &&
            @comment == other.comment
        end
        alias_method :==, :eql?
      end
    end
  end
end
