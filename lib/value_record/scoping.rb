# frozen_string_literal: true

require "value_record/persistence"
require "value_record/relation"

module ValueRecord
  module Scoping
    # Kernel puts these private methods on every object. The library never calls them
    # on a model or a relation, so a scope can use the name.
    KERNEL_NAMES_FOR_SCOPES = %i[open].freeze
    private_constant :KERNEL_NAMES_FOR_SCOPES

    def relation_class
      return @relation_class if defined?(@relation_class)

      parent = superclass.respond_to?(:relation_class) ? superclass.relation_class : Relation
      @relation_class = Class.new(parent) do
        def self.to_s
          Relation.to_s
        end
      end
    end

    def all
      if respond_to?(:cached_root_relation, true)
        return cached_root_relation(relation_class)
      end

      relation_class.new(self, table: arel_table, executor: query_executor, predicate_builder: predicate_builder)
    end

    def scopes
      return @scopes || {}.freeze unless superclass.respond_to?(:scopes)

      inherited = superclass.scopes
      return @scopes || {}.freeze if inherited.empty?

      @scopes ? inherited.merge(@scopes).freeze : inherited
    end

    # A subclass can override an inherited scope once. Each model owns its declarations.
    def scope(name, body)
      name = scope_name!(name)
      raise ArgumentError, "scope body must respond to #call" unless body.respond_to?(:call)

      if body.is_a?(Proc) && body.parameters.empty?
        relation_class.define_method(name) do
          result = instance_exec(&body)
          next self if result.nil?
          unless result.is_a?(Relation) && result.model == model && result.table == table
            raise TypeError, "scope #{name.inspect} must return nil or a ValueRecord::Relation for the same model and table"
          end

          result.instance_of?(self.class) ? result : with_state(result.state)
        end

        define_singleton_method(name) do
          all.public_send(name)
        end
      else
        relation_class.define_method(name) do |*args, **kwargs, &block|
          result = if body.is_a?(Proc)
            instance_exec(*args, **kwargs, &body)
          else
            body.call(self, *args, **kwargs, &block)
          end
          next self if result.nil?
          unless result.is_a?(Relation) && result.model == model && result.table == table
            raise TypeError, "scope #{name.inspect} must return nil or a ValueRecord::Relation for the same model and table"
          end

          result.instance_of?(self.class) ? result : with_state(result.state)
        end

        define_singleton_method(name) do |*args, **kwargs, &block|
          all.public_send(name, *args, **kwargs, &block)
        end
      end

      @scopes = (@scopes || {}).merge(name => body).freeze
    end

    private

    def scope_name!(name)
      valid_type = name.is_a?(Symbol) || name.is_a?(String)
      unless valid_type && /\A[[:alpha:]_][[:alnum:]_]*\z/.match?(name)
        raise ArgumentError, "invalid scope name: #{name.inspect}"
      end

      name = name.to_sym
      raise ArgumentError, "scope #{name.inspect} is already declared on #{self}" if @scopes&.key?(name)

      if scope_conflict?(name)
        raise ArgumentError, "scope #{name.inspect} conflicts with an existing model or relation method"
      end
      name
    end

    def scope_conflict?(name)
      if KERNEL_NAMES_FOR_SCOPES.include?(name)
        return false if method(name).owner == Kernel

        return !scopes.key?(name) || method(name).owner == singleton_class
      end
      return true if Relation.method_defined?(name) || Relation.private_method_defined?(name)
      return true if Persistence.method_defined?(name) || Persistence.private_method_defined?(name)
      return false unless respond_to?(name, true)

      !scopes.key?(name) || method(name).owner == singleton_class
    end
  end
end
