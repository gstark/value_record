# frozen_string_literal: true

module ValueRecord
  module Associations
    class Reflection < Data.define(:macro, :name, :owner_class, :class_name, :explicit_table_name, :foreign_key, :primary_key)
      def belongs_to?
        macro == :belongs_to
      end

      def has_one?
        macro == :has_one
      end

      def has_many?
        macro == :has_many
      end

      alias_method :collection?, :has_many?

      def target_class
        target = resolve_target
        return target if target.is_a?(Class) && target < ValueRecord::Record

        raise TargetClassNotFoundError, "cannot resolve #{class_name} for #{owner_class}.#{name} as a ValueRecord::Record subclass"
      end

      def table_name
        return explicit_table_name if explicit_table_name

        target = target_class
        return target.table_name if target.respond_to?(:table_name)

        Naming.pluralize(Naming.underscore(class_name.split("::").last))
      end

      def foreign_key
        super || default_foreign_key
      end

      def primary_key
        super || default_primary_key
      end

      def owner_key
        belongs_to? ? foreign_key : primary_key
      end

      def target_key
        belongs_to? ? primary_key : foreign_key
      end

      def join_keys
        {owner_key:, target_key:}.freeze
      end

      private

      def resolve_target
        namespace = owner_class.name.to_s.rpartition("::").first
        unless namespace.empty? || class_name.start_with?("::")
          qualified = "#{namespace}::#{class_name}"
          return Object.const_get(qualified, false) if constant_defined?(qualified)
        end

        Object.const_get(class_name, false) if constant_defined?(class_name)
      end

      def constant_defined?(path)
        Object.const_defined?(path, false)
      rescue TypeError
        # A constant along the path exists but cannot contain other constants.
        false
      end

      def default_foreign_key
        return :"#{name}_id" if belongs_to?
        unless owner_class.name
          raise InvalidAssociationError, "specify foreign_key for #{name.inspect} on an anonymous class"
        end

        :"#{Naming.underscore(owner_class.name.split("::").last)}_id"
      end

      def default_primary_key
        model = belongs_to? ? target_class : owner_class
        key = if !model.primary_key_explicit? && model.respond_to?(:schema_cache) && (cache = model.schema_cache)
          cache.fetch(belongs_to? ? table_name : model.table_name).primary_key
        else
          model.primary_key
        end
        key&.to_sym || :id
      end
    end
  end
end
