# frozen_string_literal: true

module ValueRecord
  module Associations
    module Declarations
      module SchemaValidation
        private

        def normalize_field_names(columns)
          super.tap { |names| validate_association_field_conflicts!(names) }
        end
      end
      private_constant :SchemaValidation

      def self.extended(model)
        model.singleton_class.prepend(SchemaValidation) unless model.singleton_class < SchemaValidation
      end

      %i[belongs_to has_one has_many].each do |macro|
        define_method(macro) do |name, class_name: nil, table_name: nil, foreign_key: nil, primary_key: nil, **options|
          order = options.delete(:order) if macro == :has_many
          reject_unsupported_options!(options) unless options.empty?
          declare_association(macro, name, class_name:, table_name:, foreign_key:, primary_key:, order:)
        end
      end

      EMPTY_ASSOCIATIONS = {}.freeze
      private_constant :EMPTY_ASSOCIATIONS

      def associations
        return @associations || EMPTY_ASSOCIATIONS unless superclass.respond_to?(:associations)

        inherited = superclass.associations
        return @associations || EMPTY_ASSOCIATIONS if inherited.empty?

        # Anonymous subclasses without their own key or schema share the declaration metadata.
        if name || primary_key_explicit? || (respond_to?(:schema_cache) && schema_cache)
          @inherited_reflections ||= {}
          inherited = inherited.transform_values do |reflection|
            @inherited_reflections[reflection] ||= reflection.with(owner_class: self)
          end.freeze
        end

        @associations ? inherited.merge(@associations).freeze : inherited
      end

      def reflect_on_association(name)
        associations[name.to_sym]
      end

      def reflect_on_association!(name)
        associations.fetch(name.to_sym) do
          raise AssociationError, "association #{name.inspect} is not declared on #{self}"
        end
      end

      def validate_association_field_conflicts!(columns)
        declared = associations
        columns.each do |column|
          name = column.to_sym
          field_conflict!(name) if declared.key?(name)
        end
      end

      private

      def declare_association(macro, name, class_name:, table_name:, foreign_key:, primary_key:, order:)
        name = identifier!(name, "association name")
        if associations.key?(name)
          raise InvalidAssociationError, "association #{name.inspect} is already declared on #{self}"
        end
        field_conflict!(name) if members.include?(name)

        class_name = Naming.infer_class_name(macro, name) if class_name.nil?
        validate_association_names!(class_name, table_name)
        reflection = Reflection.new(macro:, name:, owner_class: self, class_name: -class_name,
          explicit_table_name: table_name && -table_name,
          foreign_key: (foreign_key.nil? ? nil : identifier!(foreign_key, :foreign_key)),
          primary_key: (primary_key.nil? ? nil : identifier!(primary_key, :primary_key)),
          order: Array(order).map { |column| identifier!(column, :order) }.freeze)
        @associations = (@associations || {}).merge(name => reflection).freeze
        reflection
      end

      def reject_unsupported_options!(options)
        if options.key?(:polymorphic)
          raise InvalidAssociationError, "polymorphic associations are not supported"
        end
        if options.key?(:through)
          raise InvalidAssociationError, "through associations are not supported"
        end

        raise InvalidAssociationError, "unsupported association option(s): #{options.keys.join(", ")}"
      end

      def validate_association_names!(class_name, table_name)
        unless class_name.is_a?(String) && /\A(?:::)?[[:upper:]][[:alnum:]_]*(?:::[[:upper:]][[:alnum:]_]*)*\z/.match?(class_name)
          raise InvalidAssociationError, "invalid class_name: #{class_name.inspect}"
        end
        return if table_name.nil? || (table_name.is_a?(String) && !table_name.strip.empty?)

        raise InvalidAssociationError, "invalid table_name: #{table_name.inspect}"
      end

      def field_conflict!(name)
        raise InvalidAssociationError, "association #{name.inspect} conflicts with field #{name.inspect} on #{self}"
      end

      def identifier!(value, label)
        if (value.is_a?(Symbol) || value.is_a?(String)) && /\A[[:alpha:]_][[:alnum:]_]*\z/.match?(value)
          return value.to_sym
        end

        raise InvalidAssociationError, "invalid #{label}: #{value.inspect}"
      end
    end
  end
end
