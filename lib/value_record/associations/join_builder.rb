# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/errors"

module ValueRecord
  module Associations
    class UnknownAssociationError < AssociationError
    end

    class JoinBuilder
      JOIN_CLASSES = {inner: Arel::Nodes::InnerJoin, left: Arel::Nodes::OuterJoin}.freeze
      private_constant :JOIN_CLASSES

      Join = Data.define(:name, :type, :table, :owner_key, :target_key) do
        def initialize(name:, type:, table:, owner_key:, target_key:)
          unless JOIN_CLASSES.key?(type) && [name, owner_key, target_key].all?(Symbol)
            raise ArgumentError, "invalid association join"
          end
          unless table.is_a?(Arel::Table) && table.frozen? && table.name.instance_of?(String) && table.name.frozen?
            raise ArgumentError, "expected a frozen join table"
          end
          super
        end
      end

      def initialize(model, table)
        @model = model
        @table = table
      end

      def build(existing, associations, type)
        additions = associations.map do |name|
          reflection = reflection_for(name)
          target = Arel::Table.new(-reflection.table_name.to_s).freeze
          Join.new(name: reflection.name, type:, table: target, **reflection.join_keys)
        end
        combine(existing, additions)
      end

      def combine(existing, additions)
        return existing if additions.empty?

        tables = {@table.name => true}
        (existing | additions).each do |join|
          if tables.key?(join.table.name)
            raise ArgumentError, "joining #{join.table.name} more than once requires a table alias"
          end
          tables[join.table.name] = true
        end
      end

      def self.apply(manager, table, joins)
        joins.each do |join|
          condition = join.table[join.target_key].eq(table[join.owner_key])
          manager.join(join.table, JOIN_CLASSES.fetch(join.type)).on(condition)
        end
      end

      private

      def reflection_for(name)
        unless association_name?(name)
          raise ArgumentError, "expected a direct association name, got #{name.inspect}"
        end
        unless @model.respond_to?(:reflect_on_association)
          raise ArgumentError, "#{@model} does not declare associations"
        end

        @model.reflect_on_association(name) ||
          raise(UnknownAssociationError, "association #{name.inspect} is not declared on #{@model}")
      end

      def association_name?(name)
        (name.is_a?(Symbol) || name.instance_of?(String)) && /\A[[:alpha:]_][[:alnum:]_]*\z/.match?(name)
      end
    end
  end
end
