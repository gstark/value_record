# frozen_string_literal: true

require "value_record/record"

module ValueRecord
  module Associations
    class Preloader
      DEFAULT_BATCH_SIZE = 1_000
      private_constant :DEFAULT_BATCH_SIZE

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
        names = association_names(associations)
        return [].freeze if records.empty?

        reflections = names.map { |name| State.reflection!(model, name) }
        if (collection = reflections.find(&:has_many?))
          raise AssociationError, "cannot preload has_many association #{model}.#{collection.name}"
        end

        loaded = Array.new(records.size) { {} }
        reflections.each { |reflection| load_association(records, reflection, loaded) }

        records.map.with_index do |record, i|
          model.send(:with_loaded_associations, record, loaded[i])
        end.freeze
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

      def association_names(associations)
        names = associations.is_a?(Array) ? associations : [associations]
        seen = {}
        names.each do |name|
          unless name.is_a?(String) || name.is_a?(Symbol)
            raise ArgumentError, "association names must be Strings or Symbols"
          end

          key = name.to_sym
          raise InvalidAssociationError, "duplicate association: #{key.inspect}" if seen.key?(key)

          seen[key] = true
        end
        seen.keys
      end

      def load_association(records, reflection, loaded)
        owner_key, target_key = reflection.join_keys.values_at(:owner_key, :target_key)
        keys = records.map { |record| record.to_h.fetch(owner_key) }
        index = targets_by_key(reflection, target_key, keys.compact.uniq)
        keys.each_with_index { |key, i| loaded[i][reflection.name] = index[key] }
      end

      def targets_by_key(reflection, target_key, keys)
        return {} if keys.empty?

        # The target model supplies its own query executor and adapter.
        target_class = reflection.target_class
        unless target_class.respond_to?(:where)
          raise ConfigurationError, "configure ValueRecord::Querying on #{target_class} to preload #{reflection.name}"
        end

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
    end
  end
end
