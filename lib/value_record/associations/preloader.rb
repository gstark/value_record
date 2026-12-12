# frozen_string_literal: true

require "value_record/record"

module ValueRecord
  module Associations
    class Preloader
      DEFAULT_BATCH_SIZE = 1_000
      EMPTY_COLLECTION = [].freeze
      EMPTY_PLAN = [].freeze
      SpecNode = Struct.new(:leaf, :children)
      PlanNode = Data.define(:reflection, :children)
      private_constant :DEFAULT_BATCH_SIZE, :EMPTY_COLLECTION, :EMPTY_PLAN, :SpecNode, :PlanNode

      def self.preload(records, associations, batch_size: DEFAULT_BATCH_SIZE)
        new(batch_size:).preload(records, associations)
      end

      def initialize(batch_size: DEFAULT_BATCH_SIZE)
        unless batch_size.is_a?(Integer) && batch_size.positive?
          raise ArgumentError, "batch_size must be a positive Integer"
        end

        @batch_size = batch_size
      end

      def preload(records, associations)
        model = owner_class(records)
        spec_tree = normalize_spec(associations)
        return EMPTY_COLLECTION if records.empty?
        return records.dup.freeze if spec_tree.empty?

        plan = build_plan(model, spec_tree)
        preload_plan(records, model, plan)
      end

      private

      def owner_class(records)
        raise TypeError, "records must be an Array" unless records.is_a?(Array)
        return if records.empty?

        model = records.first.class
        unless model <= Record && records.all? { |record| record.instance_of?(model) }
          raise TypeError, "records must be ValueRecord::Record instances of the same class"
        end
        model
      end

      def normalize_spec(spec)
        case spec
        when Symbol, String
          {spec.to_sym => SpecNode.new(true, {})}
        when Array
          spec.each_with_object({}) do |entry, merged|
            merge_spec_trees!(merged, normalize_spec(entry))
          end
        when Hash
          raise ArgumentError, "association specification cannot be an empty Hash" if spec.empty?

          spec.each_with_object({}) do |(key, nested), normalized|
            name = association_key(key)
            raise InvalidAssociationError, "duplicate association: #{name.inspect}" if normalized.key?(name)

            children = normalize_spec(nested)
            normalized[name] = SpecNode.new(children.empty?, children)
          end
        else
          raise ArgumentError, "association specification must be a Symbol, String, Array, or Hash"
        end
      end

      def association_key(key)
        return key.to_sym if key.is_a?(Symbol) || key.is_a?(String)

        raise ArgumentError, "association names must be Strings or Symbols"
      end

      def merge_spec_trees!(target, additions)
        additions.each do |name, incoming|
          if (existing = target[name])
            if existing.leaf && incoming.leaf
              raise InvalidAssociationError, "duplicate association: #{name.inspect}"
            end

            existing.leaf ||= incoming.leaf
            merge_spec_trees!(existing.children, incoming.children)
          else
            target[name] = incoming
          end
        end
        target
      end

      def build_plan(model, spec_tree)
        spec_tree.map do |name, node|
          reflection = State.reflection!(model, name)
          children = node.children.empty? ? EMPTY_PLAN : build_plan(reflection.target_class, node.children)
          PlanNode.new(reflection:, children:)
        end.freeze
      end

      def preload_plan(records, model, plan)
        return records.dup.freeze if plan.empty?

        loaded = Array.new(records.size) { {} }
        plan.each { |node| load_node(records, node, loaded) }

        records.map.with_index do |record, i|
          existing = record.loaded_associations
          additions = loaded[i]
          merged = existing.empty? ? additions.freeze : existing.merge(additions).freeze
          model.send(:with_trusted_loaded_associations, record, merged)
        end.freeze
      end

      def load_node(records, node, loaded)
        reflection = node.reflection
        owner_key, target_key = reflection.join_keys.values_at(:owner_key, :target_key)
        keys = records.map { |record| record.to_h.fetch(owner_key) }
        distinct_keys = keys.compact.uniq

        if reflection.has_many?
          load_collection(reflection, target_key, keys, distinct_keys, node.children, loaded)
        else
          load_singular(reflection, target_key, keys, distinct_keys, node.children, loaded)
        end
      end

      def load_collection(reflection, target_key, keys, distinct_keys, child_plan, loaded)
        children = fetch_collection_targets(reflection, target_key, distinct_keys)
        unless child_plan.empty? || children.empty?
          children = preload_plan(children, reflection.target_class, child_plan)
        end

        grouped = {}
        children.each { |child| (grouped[child.to_h.fetch(target_key)] ||= []) << child }
        grouped.each_value(&:freeze)

        keys.each_with_index do |key, i|
          loaded[i][reflection.name] = key.nil? ? EMPTY_COLLECTION : grouped.fetch(key, EMPTY_COLLECTION)
        end
      end

      def load_singular(reflection, target_key, keys, distinct_keys, child_plan, loaded)
        index = targets_by_key(reflection, target_key, distinct_keys)
        unless child_plan.empty? || index.empty?
          preloaded = preload_plan(index.values, reflection.target_class, child_plan)
          index = index.keys.zip(preloaded).to_h
        end

        keys.each_with_index do |key, i|
          loaded[i][reflection.name] = key.nil? ? nil : index[key]
        end
      end

      def fetch_collection_targets(reflection, target_key, keys)
        return EMPTY_COLLECTION if keys.empty?

        target_class = queryable_target_class(reflection)
        order_pk = target_primary_key(target_class)

        fetched = []
        keys.each_slice(@batch_size) do |batch|
          relation = target_class.where(target_key => batch)
          relation = relation.order(order_pk => :asc) if order_pk
          fetched.concat(relation.to_a)
        end
        fetched
      end

      def targets_by_key(reflection, target_key, keys)
        return {} if keys.empty?

        target_class = queryable_target_class(reflection)
        index = {}
        keys.each_slice(@batch_size) do |batch|
          target_class.where(target_key => batch).to_a.each do |target|
            key = target.to_h.fetch(target_key)
            # has_one permits at most one row. Query order must never select a winner.
            if reflection.has_one? && index.key?(key)
              raise AmbiguousHasOneError, "multiple #{target_class} rows for #{reflection.owner_class}.#{reflection.name}"
            end
            index[key] = target
          end
        end
        index
      end

      def queryable_target_class(reflection)
        # The target model supplies its own query executor and adapter.
        target_class = reflection.target_class
        unless target_class.respond_to?(:where)
          raise ConfigurationError, "configure ValueRecord::Querying on #{target_class} to preload #{reflection.name}"
        end

        target_class
      end

      def target_primary_key(target_class)
        pk = target_class.respond_to?(:primary_key) ? target_class.primary_key : nil
        return nil if pk.nil? || pk == false

        if target_class.respond_to?(:schema_cache) && !target_class.schema_cache.nil? && target_class.respond_to?(:table_metadata)
          return target_class.table_metadata.primary_key
        end

        pk
      end
    end
  end
end
