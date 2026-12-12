# frozen_string_literal: true

require "value_record/errors"

module ValueRecord
  class Relation
    module FinderMethods
      def find(*ids)
        if ids.length > 1 || (ids.length == 1 && ids.first.is_a?(Array))
          raise ArgumentError, "find accepts a single primary key value (batch array/multi-ID find is not supported yet)"
        end

        raise_missing_primary_key! if explicitly_keyless_model?

        if ids.empty? || ids.first.nil?
          pk = @model.respond_to?(:primary_key) ? @model.primary_key : nil
          raise RecordNotFound.new(
            "Couldn't find #{model_label} without an ID",
            model: model_label,
            primary_key: pk
          )
        end

        id = ids.first
        if defined?(ValueRecord::Record) && id.is_a?(ValueRecord::Record)
          raise ArgumentError, "You are passing an instance of ValueRecord::Record to `find`. Please pass the primary key value instead."
        end

        pk = resolve_primary_key!
        record = where(pk => id).limit(single_row_limit).to_a.first
        return record unless record.nil?

        raise RecordNotFound.new(
          "Couldn't find #{model_label} with primary key #{pk.inspect}",
          model: model_label,
          primary_key: pk,
          id: id
        )
      end

      def find_by(*args, **kwargs)
        if args.empty? && kwargs.empty?
          raise ArgumentError, "find_by requires at least one condition"
        end

        where(*args, **kwargs).limit(single_row_limit).to_a.first
      end

      def find_by!(*args, **kwargs)
        if args.empty? && kwargs.empty?
          raise ArgumentError, "find_by! requires at least one condition"
        end

        record = find_by(*args, **kwargs)
        return record unless record.nil?

        raise RecordNotFound.new("Couldn't find #{model_label}", model: model_label)
      end

      def first(limit = nil)
        if limit.nil?
          ordered_for_finder.limit(single_row_limit).to_a.first
        else
          unless limit.is_a?(Integer) && limit >= 0
            raise ArgumentError, "first limit must be a non-negative Integer or nil"
          end

          effective_limit = limit_value.nil? ? limit : [limit_value, limit].min
          ordered_for_finder.limit(effective_limit).to_a
        end
      end

      def first!
        record = first
        return record unless record.nil?

        raise RecordNotFound.new("Couldn't find #{model_label}", model: model_label)
      end

      private

      def ordered_for_finder
        return self unless order_values.empty?

        pk = resolve_primary_key!
        order(pk => :asc)
      end

      def single_row_limit
        (limit_value == 0) ? 0 : 1
      end

      def explicitly_keyless_model?
        return false unless @model.respond_to?(:primary_key)

        pk = @model.primary_key
        pk.nil? || pk == false
      end

      def resolve_primary_key!
        pk = resolve_primary_key
        return pk unless pk.nil? || pk == false

        raise_missing_primary_key!
      end

      def raise_missing_primary_key!
        raise MissingPrimaryKeyError, "Primary key is not defined for #{model_label} (#{@table.name.inspect})"
      end

      def resolve_primary_key
        return nil if explicitly_keyless_model?

        metadata = resolve_table_metadata
        return metadata.primary_key unless metadata.nil?

        @model.respond_to?(:primary_key) ? @model.primary_key : nil
      end

      def resolve_table_metadata
        if @model.respond_to?(:schema_cache) && !@model.schema_cache.nil?
          if @model.respond_to?(:table_metadata) && @model.respond_to?(:table_name) && @table.name == @model.table_name
            return @model.table_metadata
          end

          return @model.schema_cache.fetch(@table.name)
        end

        if @executor.respond_to?(:schema_cache) && !@executor.schema_cache.nil?
          pk_override = @executor.respond_to?(:primary_key) ? @executor.primary_key : nil
          return @executor.schema_cache.fetch(@table.name, primary_key: pk_override)
        end

        nil
      end
    end
  end
end
