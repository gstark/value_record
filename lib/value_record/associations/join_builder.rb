# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/errors"
require "value_record/associations/naming"

module ValueRecord
  module AssociationLookup
    private

    def reflection_for(model, name)
      raise ArgumentError, "expected an association name, got #{name.inspect}" unless association_name?(name)
      raise ArgumentError, "#{model} does not declare associations" unless model.respond_to?(:reflect_on_association)

      model.reflect_on_association(name) ||
        raise(Associations::UnknownAssociationError, "association #{name.inspect} is not declared on #{model}")
    end
  end
  private_constant :AssociationLookup

  module Associations
    class UnknownAssociationError < AssociationError
    end

    class JoinBuilder
      include AssociationLookup

      JOIN_CLASSES = {inner: Arel::Nodes::InnerJoin, left: Arel::Nodes::OuterJoin}.freeze
      EMPTY_PATH = [].freeze
      MAX_ALIAS_BYTES = 63
      private_constant :JOIN_CLASSES, :EMPTY_PATH, :MAX_ALIAS_BYTES

      def self.frozen_relation?(relation)
        case relation
        when Arel::Table
          relation.frozen? &&
            relation.name.instance_of?(String) && relation.name.frozen? &&
            (relation.table_alias.nil? || (relation.table_alias.instance_of?(String) && relation.table_alias.frozen?))
        when Arel::Nodes::TableAlias
          relation.frozen? &&
            frozen_relation?(relation.relation) &&
            relation.name.instance_of?(String) && relation.name.frozen?
        else
          false
        end
      end

      Join = Data.define(:path, :type, :table, :parent, :reflection) do
        def initialize(path:, type:, table:, parent:, reflection:)
          unless JOIN_CLASSES.key?(type) && reflection.instance_of?(Reflection) && reflection.frozen?
            raise ArgumentError, "invalid association join"
          end
          unless path.is_a?(Array) && !path.empty? && path.frozen? && path.all?(Symbol)
            raise ArgumentError, "expected a frozen non-empty association path"
          end
          unless JoinBuilder.frozen_relation?(table) && JoinBuilder.frozen_relation?(parent)
            raise ArgumentError, "expected a frozen join table"
          end
          super
        end

        # Building and validating a join path must not read the catalog.
        def owner_key
          reflection.owner_key
        end

        def target_key
          reflection.target_key
        end

        def name
          path.last
        end

        def table_name
          table.is_a?(Arel::Nodes::TableAlias) ? table.relation.name : table.name
        end

        def table_alias
          table.table_alias
        end

        def effective_name
          table.table_alias || table.name
        end

        def arel_table
          table
        end

        def parent_alias
          parent.table_alias || parent.name
        end
      end

      def initialize(model, table)
        @model = model
        @table = table
      end

      def build(existing, associations, type)
        joins = existing.dup
        by_path = joins.each_with_object({}) { |join, map| map[join.path] = join }
        used_names = build_used_names(joins)

        associations.each do |spec|
          walk_spec(spec, @model, EMPTY_PATH, @table, type, joins, by_path, used_names)
        end

        joins.freeze
      end

      def combine(existing, additions)
        return existing if additions.empty?

        joins = existing.dup
        by_path = joins.each_with_object({}) { |join, map| map[join.path] = join }
        used_names = build_used_names(joins)

        additions.each do |join|
          if (current = by_path[join.path])
            if current.type != join.type
              raise ArgumentError, "conflicting join types for #{join.path.join(".")}: cannot combine #{current.type} and #{join.type}"
            end
            next
          end

          parent = parent_table_for(join.path, by_path)
          table = resolve_combined_table(join, parent, used_names)
          resolved = (table == join.table && parent == join.parent) ? join : join.with(table:, parent:)
          joins << resolved
          by_path[resolved.path] = resolved
          record_used_name(used_names, resolved.effective_name)
        end

        joins.freeze
      end

      def self.apply(manager, _table, joins)
        joins.each do |join|
          condition = join.table[join.target_key].eq(join.parent[join.owner_key])
          manager.join(join.table, JOIN_CLASSES.fetch(join.type)).on(condition)
        end
      end

      private

      def walk_spec(spec, model, parent_path, parent_table, type, joins, by_path, used_names)
        case spec
        when Symbol, String
          add_hop(spec, model, parent_path, parent_table, type, leaf: true, joins:, by_path:, used_names:)
        when Array
          raise ArgumentError, "join association array cannot be empty" if spec.empty?

          spec.each do |entry|
            walk_spec(entry, model, parent_path, parent_table, type, joins, by_path, used_names)
          end
        when Hash
          raise ArgumentError, "join association hash cannot be empty" if spec.empty?

          spec.each do |key, nested|
            join, reflection = add_hop(key, model, parent_path, parent_table, type, leaf: false, joins:, by_path:, used_names:)
            walk_spec(nested, reflection.target_class, join.path, join.table, type, joins, by_path, used_names)
          end
        else
          raise ArgumentError, "expected an association name, Array, or Hash, got #{spec.inspect}"
        end
      end

      def add_hop(name, model, parent_path, parent_table, type, leaf:, joins:, by_path:, used_names:)
        reflection = reflection_for(model, name)
        path = (parent_path + [reflection.name]).freeze

        if (current = by_path[path])
          if current.type != type && (leaf || type == :inner)
            raise ArgumentError, "conflicting join types for #{path.join(".")}: cannot combine #{current.type} and #{type}"
          end
          return [current, reflection]
        end

        target_name = -reflection.table_name.to_s
        target = allocate_table(target_name, reflection, parent_table, used_names)
        join = Join.new(path:, type:, table: target, parent: parent_table, reflection:)
        joins << join
        by_path[path] = join
        record_used_name(used_names, join.effective_name)
        [join, reflection]
      end

      def parent_table_for(path, by_path)
        return @table if path.size == 1

        parent_path = path[0...-1]
        parent_join = by_path[parent_path]
        raise ArgumentError, "missing parent join for #{path.join(".")}" unless parent_join

        parent_join.table
      end

      def resolve_combined_table(join, parent, used_names)
        target_name = join.table_name
        return Arel::Table.new(-target_name).freeze unless name_conflicts?(used_names, target_name)

        reflection = reflection_for_path(join.path)
        allocate_table(target_name, reflection, parent, used_names)
      end

      def allocate_table(target_name, reflection, parent_table, used_names)
        base_table = Arel::Table.new(-target_name).freeze
        return base_table unless name_conflicts?(used_names, target_name)

        alias_name = allocate_alias(reflection, parent_table, used_names)
        Arel::Nodes::TableAlias.new(base_table, -alias_name).freeze
      end

      def build_used_names(joins)
        used_names = {exact: {}, unqualified: {}, base: {}}
        record_used_name(used_names, @table.name)
        record_used_name(used_names, @table.table_alias) if @table.table_alias
        joins.each { |join| record_used_name(used_names, join.effective_name) }
        used_names
      end

      def record_used_name(used_names, name)
        str = name.to_s
        base = correlation_name(str)
        used_names[:exact][str] = true
        used_names[:base][base] = true
        used_names[:unqualified][str] = true unless str.include?(".")
      end

      def name_conflicts?(used_names, name)
        str = name.to_s
        return true if used_names[:exact].key?(str)

        base = correlation_name(str)
        if str.include?(".")
          used_names[:unqualified].key?(base)
        else
          used_names[:base].key?(base)
        end
      end

      def correlation_name(name)
        str = name.to_s
        dot = str.rindex(".")
        dot ? str[(dot + 1)..] : str
      end

      def allocate_alias(reflection, parent_table, used_names)
        association_segment = reflection.has_many? ? reflection.name.to_s : Naming.pluralize(reflection.name.to_s)
        # An alias must be a single identifier even when its parent is schema-qualified.
        parent_table_name = real_table_name(parent_table).tr(".", "_")
        base_alias = truncate_identifier("#{association_segment}_#{parent_table_name}", MAX_ALIAS_BYTES)
        return base_alias unless name_conflicts?(used_names, base_alias)

        suffix = 2
        loop do
          tag = "_#{suffix}"
          prefix = truncate_identifier(base_alias, MAX_ALIAS_BYTES - tag.bytesize)
          candidate = "#{prefix}#{tag}"
          return candidate unless name_conflicts?(used_names, candidate)

          suffix += 1
        end
      end

      def truncate_identifier(name, max_bytes)
        return name if name.bytesize <= max_bytes

        result = +""
        name.each_char do |ch|
          break if result.bytesize + ch.bytesize > max_bytes

          result << ch
        end
        result
      end

      def real_table_name(relation)
        relation.is_a?(Arel::Nodes::TableAlias) ? relation.relation.name : relation.name
      end

      def reflection_for_path(path)
        model = @model
        last_index = path.size - 1
        reflection = nil
        path.each_with_index do |segment, index|
          reflection = reflection_for(model, segment)
          model = reflection.target_class if index < last_index
        end
        reflection
      end

      def association_name?(name)
        (name.is_a?(Symbol) || name.instance_of?(String)) && /\A[[:alpha:]_][[:alnum:]_]*\z/.match?(name)
      end
    end
  end
end
