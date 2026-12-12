# frozen_string_literal: true

require "value_record/errors"
require "value_record/relation/batches"
require "value_record/relation/bulk_mutations"

module ValueRecord
  class Relation
    module FinderMethods
      include Batches
      include BulkMutations

      SQL_FRAGMENT_PATTERN = /[=<>()!;`]|--|\*\/|\/\*|\s+(?:AND|OR|IS|NOT|IN|LIKE|ILIKE|BETWEEN|EXISTS|SELECT|UNION)\s+/i
      private_constant :SQL_FRAGMENT_PATTERN

      def find(*ids)
        raise_missing_primary_key! if explicitly_keyless_model?

        if ids.length == 1
          id = ids[0]
          if !id.nil? && !id.is_a?(Array) && !(defined?(ValueRecord::Record) && id.is_a?(ValueRecord::Record)) &&
              point_template_eligible?(check_predicate_builder: true)
            record = @executor.execute_find_by_pk(self, id)
            raise_missing_primary_key! if record.equal?(:missing_pk)
            unless record.equal?(:fallback)
              return record unless record.nil?

              pk = resolve_primary_key!
              raise RecordNotFound.new(
                "Couldn't find #{model_label} with primary key #{pk.inspect}",
                model: model_label,
                primary_key: pk,
                id: id
              )
            end
          end
        end

        many = ids.length > 1 || ids.first.is_a?(Array)
        if ids.length == 1 && ids.first.is_a?(Array)
          ids = ids.first
          return EMPTY_RESULT if ids.empty?
        end

        if ids.empty?
          pk = @model.respond_to?(:primary_key) ? @model.primary_key : nil
          raise RecordNotFound.new(
            "Couldn't find #{model_label} without an ID",
            model: model_label,
            primary_key: pk
          )
        end

        if ids.any?(&:nil?)
          pk = @model.respond_to?(:primary_key) ? @model.primary_key : nil
          if many
            raise RecordNotFound.new(
              "Couldn't find all #{model_label} records with primary key #{pk.inspect}",
              model: model_label,
              primary_key: pk,
              id: ids
            )
          end
          raise RecordNotFound.new(
            "Couldn't find #{model_label} without an ID",
            model: model_label,
            primary_key: pk
          )
        end

        if defined?(ValueRecord::Record) && ids.any?(ValueRecord::Record)
          raise ArgumentError, "You are passing an instance of ValueRecord::Record to `find`. Please pass the primary key value instead."
        end

        pk = resolve_primary_key!
        return find_many(pk, ids) if many

        id = ids.first
        record = where(pk => id).take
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

        where(*args, **kwargs).take
      end

      def find_by!(*args, **kwargs)
        if args.empty? && kwargs.empty?
          raise ArgumentError, "find_by! requires at least one condition"
        end

        find_by(*args, **kwargs) || raise_record_not_found!
      end

      def first(limit = nil)
        if limit.nil? && !explicitly_keyless_model? && point_template_eligible?
          record = @executor.execute_first(self)
          raise_missing_primary_key! if record.equal?(:missing_pk)
          return record
        end
        return ordered_for_finder.take if limit.nil?

        validate_finder_count!(limit)
        ordered_for_finder.limit(capped_limit(limit)).to_a
      end

      def first!
        first || raise_record_not_found!
      end

      def last(count = UNSPECIFIED)
        single = count.equal?(UNSPECIFIED)
        validate_finder_count!(count) unless single
        return EMPTY_RESULT if count == 0

        if limit_value || offset_value
          rows = ordered_for_finder.to_a
          return single ? rows.last : rows.last(count).freeze
        end

        single ? reverse_order.take : reverse_order.limit(count).to_a.reverse.freeze
      end

      def last!
        last || raise_record_not_found!
      end

      def take(count = UNSPECIFIED)
        if count.equal?(UNSPECIFIED) && point_template_eligible?
          return @executor.execute_take(self)
        end
        return limit(capped_limit(1)).to_a.first if count.equal?(UNSPECIFIED)

        validate_finder_count!(count)
        return EMPTY_RESULT if count == 0

        limit(capped_limit(count)).to_a
      end

      def take!
        take || raise_record_not_found!
      end

      def exists?(conditions = :none)
        return false if null_relation? || limit_value == 0 || !conditions

        case conditions
        when :none
          exists_in_scope?
        when Hash, Arel::Nodes::BoundSqlLiteral
          where(conditions).exists?
        when Array, Range, Relation, Arel::Nodes::Node, Arel::Nodes::SqlLiteral
          raise ArgumentError, "exists? expects a scalar key, a Hash or a bound SQL expression"
        when String
          if SQL_FRAGMENT_PATTERN.match?(conditions)
            raise ArgumentError, "exists? expects a scalar key, a Hash or a bound SQL expression"
          end

          where(resolve_primary_key! => conditions).exists?
        else
          if defined?(ValueRecord::Record) && conditions.is_a?(ValueRecord::Record)
            raise ArgumentError, "Pass a primary key to exists? instead of a record"
          end

          where(resolve_primary_key! => conditions).exists?
        end
      end

      def any?(&block)
        block ? to_a.any?(&block) : exists?
      end

      def none?(&block)
        block ? to_a.none?(&block) : !exists?
      end

      def empty?
        !exists?
      end

      private

      def point_template_eligible?(check_predicate_builder: false)
        return false unless @state.equal?(QueryState.empty) && @executor.is_a?(Executor)
        return true unless check_predicate_builder

        @predicate_builder.nil? ||
          @predicate_builder.instance_of?(PredicateBuilder) ||
          (@predicate_builder.respond_to?(:standard_predicate_builder?) && @predicate_builder.standard_predicate_builder?)
      end

      def exists_in_scope?
        return !limit(1).to_a.empty? unless @executor.is_a?(Executor)

        scope = offset_value ? self : except(:order, :distinct)
        manager = Executor.build_select_manager(scope.limit(1))
        if offset_value && distinct_value
          # Replacing the distinct columns with a constant would collapse all rows.
          manager = Arel::SelectManager.new(manager.as("distinct_rows"))
        end
        manager.projections = [Arel.sql("1 AS one")]
        compiled = if @executor.respond_to?(:compile_manager)
          @executor.compile_manager(manager)
        else
          Arel::Compiler.compile(manager, bind_casted_literals: true)
        end
        !@executor.adapter.execute(compiled.sql, compiled.binds, category: :select).empty?
      end

      def raise_record_not_found!
        raise RecordNotFound.new("Couldn't find #{model_label}", model: model_label)
      end

      def validate_finder_count!(count)
        return if count.is_a?(Integer) && count >= 0

        raise ArgumentError, "limit must be a non-negative Integer"
      end

      def find_many(pk, ids)
        pk_type = resolve_table_metadata&.column(pk)&.type_name
        binds = ids.map { |id| finder_bind(pk, id) }.uniq { |bind| normalize_pk_lookup(bind.value_before_type_cast, pk_type) }
        offset = offset_value || 0
        remaining = [binds.size - offset, 0].max
        expected_size = limit_value ? [limit_value, remaining].min : remaining
        return EMPTY_RESULT if expected_size.zero?

        relation = if order_values.empty?
          except(:limit, :offset).where(@table[pk].in(binds))
        else
          where(@table[pk].in(binds))
        end
        unless select_values.empty? || select_values.include?(@table[pk]) || select_values.include?(@table[Arel.star])
          relation = relation.select(pk)
        end
        by_id = relation.to_a.to_h { |record| [normalize_pk_lookup(record.to_h.fetch(pk), pk_type), record] }
        records = if order_values.empty?
          ordered = binds.filter_map { |bind| by_id[normalize_pk_lookup(bind.value_before_type_cast, pk_type)] }
          ordered.slice(offset, expected_size) || EMPTY_RESULT
        else
          by_id.values
        end
        if records.size != expected_size
          raise RecordNotFound.new(
            "Couldn't find all #{model_label} records with primary key #{pk.inspect} (found #{records.size}, expected #{expected_size})",
            model: model_label,
            primary_key: pk,
            id: ids
          )
        end
        records.freeze
      end

      def normalize_pk_lookup(value, pk_type)
        return value unless value.is_a?(String)

        case pk_type
        when "citext" then value.downcase
        when "bpchar" then value.sub(/ +\z/, "")
        else value
        end
      end

      def finder_bind(pk, id)
        return @predicate_builder.build_bind_attribute(pk, id) if @predicate_builder.respond_to?(:build_bind_attribute)

        Arel::Nodes::BindParam.new(Arel::BindValue.new(name: pk, value: id))
      end

      def ordered_for_finder
        return self unless order_values.empty?

        pk = resolve_primary_key!
        order(pk => :asc)
      end

      def capped_limit(count)
        limit_value ? [limit_value, count].min : count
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
