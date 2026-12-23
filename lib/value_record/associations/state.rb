# frozen_string_literal: true

require "value_record/associations/errors"
require "value_record/value_freezer"

module ValueRecord
  module Associations
    module State
      def self.reflection!(model, name)
        if (name.is_a?(Symbol) || name.is_a?(String)) && model.respond_to?(:reflect_on_association!)
          return model.reflect_on_association!(name)
        end

        raise AssociationError, "association #{name.inspect} is not declared on #{model}"
      end

      def self.merge(model, loaded, values)
        raise ArgumentError, "loaded associations must be a Hash" unless values.is_a?(Hash)
        return loaded if values.empty?

        additions = {}
        values.each do |name, value|
          reflection = reflection!(model, name)
          if additions.key?(reflection.name)
            raise InvalidAssociationError, "duplicate association: #{reflection.name.inspect}"
          end

          additions[reflection.name] = normalize_value(reflection, value)
        end
        loaded.merge(additions).freeze
      end

      def self.after_single_update(model, loaded, changed_key, current_val, new_val)
        return loaded if loaded.empty?
        return loaded if ValueEquality.eql?(new_val, current_val)

        dropped = nil
        loaded.each_key do |name|
          reflection = model.reflect_on_association!(name)
          key = reflection.belongs_to? ? reflection.foreign_key : reflection.primary_key
          (dropped ||= []) << name if key.equal?(changed_key)
        end
        return loaded unless dropped

        loaded.except(*dropped).freeze
      end

      def self.after_update(model, loaded, attributes, updates)
        return loaded if loaded.empty?

        loaded.reject do |name, _|
          reflection = model.reflect_on_association!(name)
          key = reflection.belongs_to? ? reflection.foreign_key : reflection.primary_key
          updates.key?(key) && !ValueEquality.eql?(updates[key], attributes[key])
        end.freeze
      end

      def self.normalize_value(reflection, value)
        if reflection.collection?
          raise TypeError, "expected an Array for #{reflection.name}" unless value.is_a?(Array)

          return value.dup.freeze if value.empty?

          target = target_class(reflection)
          value.map { |record| normalize_record(record, target, reflection.name) }.freeze
        elsif !value.nil?
          normalize_record(value, target_class(reflection), reflection.name)
        end
      end
      private_class_method :normalize_value

      def self.normalize_record(record, target, name)
        raise TypeError, "expected #{target} for #{name}, got #{record.class}" unless record.is_a?(target)

        record.frozen? ? record : record.dup.freeze
      end
      private_class_method :normalize_record

      def self.target_class(reflection)
        reflection.target_class
      rescue TargetClassNotFoundError
        Record
      end
      private_class_method :target_class
    end
  end
end
