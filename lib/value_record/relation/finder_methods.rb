# frozen_string_literal: true

require "value_record/errors"
require "value_record/relation/batches"
require "value_record/relation/bulk_mutations"

module ValueRecord
  # PostgreSQL lower() follows the database locale and can differ from Ruby downcase.
  class CitextKeys
    def initialize(adapter)
      @adapter = adapter
      @folded = {}
      @pending = {}
    end

    def prepare(rows)
      rows.each { |row| add(yield(row)) }
      load_pending
    end

    def add(value)
      return unless value.is_a?(String) && !value.ascii_only? && !@folded.key?(value)

      @pending[value] = true
    end

    def load_pending
      return if @pending.empty?

      if @adapter.nil?
        @pending.each_key { |key| @folded[key] = key.downcase }
        @pending.clear
        return
      end

      bind = Types::DEFAULT_REGISTRY.resolve!(:_text).serialize(@pending.keys)
      sql = "SELECT val, pg_catalog.lower(val) FROM pg_catalog.unnest($1::text[]) AS val"
      @folded.merge!(@adapter.execute(sql, [bind], category: :select).to_h)
      @pending.clear
    end

    def fold(value)
      return value unless value.is_a?(String)

      value.ascii_only? ? value.downcase(:ascii) : @folded.fetch(value)
    end
  end
  private_constant :CitextKeys

  class Relation
    module FinderMethods
      include Batches
      include BulkMutations

      SQL_FRAGMENT_PATTERN = /[=<>()!;`]|--|\*\/|\/\*|\s+(?:AND|OR|IS|NOT|IN|LIKE|ILIKE|BETWEEN|EXISTS|SELECT|UNION)\s+/i
      NAN_KEY_SENTINEL = Object.new.freeze
      FIND_UNSPECIFIED = Object.new.freeze
      private_constant :SQL_FRAGMENT_PATTERN, :NAN_KEY_SENTINEL, :FIND_UNSPECIFIED

      def find(id = FIND_UNSPECIFIED, *rest)
        raise_missing_primary_key! if explicitly_keyless_model?

        if rest.empty? && !id.equal?(FIND_UNSPECIFIED)
          case id
          when Range, Relation, Hash, Arel::SelectManager, Arel::Nodes::Node, Arel::Nodes::SqlLiteral
            raise ArgumentError, "find expects a scalar primary key or a list of keys"
          end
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

        ids = if id.equal?(FIND_UNSPECIFIED)
          []
        else
          (rest.empty? ? [id] : [id, *rest])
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
        scope = begin
          where(pk => id)
        rescue Types::RangeError
          nil
        end
        if scope && !nil_pk_equality?(scope.where_clause.predicates.last)
          record = scope.take
          return record unless record.nil?
        end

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
        if limit.nil? && !implicit_order_column && !explicitly_keyless_model? && point_template_eligible?
          record = @executor.execute_first(self)
          raise_missing_primary_key! if record.equal?(:missing_pk)
          return record
        end
        return ordered_for_finder.take if limit.nil?

        validate_finder_count!(limit)
        return EMPTY_RESULT if limit == 0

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
        return false if null_relation? || limit_value == 0 || conditions.nil?
        return false if conditions.equal?(false) && !boolean_primary_key?

        case conditions
        when :none
          exists_in_scope?
        when Hash, Arel::Nodes::BoundSqlLiteral
          where(conditions).exists?
        when Array, Range, Relation, Arel::Nodes::Node, Arel::Nodes::SqlLiteral
          raise ArgumentError, "exists? expects a scalar key, a Hash or a bound SQL expression"
        when String
          if SQL_FRAGMENT_PATTERN.match?(conditions) && !text_key_condition?(conditions)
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
        return false unless unrestricted? && @executor.is_a?(Executor)
        return true unless check_predicate_builder
        return false if @predicate_builder.respond_to?(:custom_handlers?) && @predicate_builder.custom_handlers?

        @predicate_builder.nil? ||
          @predicate_builder.instance_of?(PredicateBuilder) ||
          (@predicate_builder.respond_to?(:standard_predicate_builder?) && @predicate_builder.standard_predicate_builder?)
      end

      def text_key_condition?(conditions)
        # Reject obvious numeric comparisons without a schema query on a cold model.
        return false if /\A\s*\w+\s+(?:=|<>|!=|[<>]=?)\s+\d+\s*\z/.match?(conditions) && !batch_schema_cached?

        metadata = resolve_table_metadata
        metadata&.primary_key && %w[text varchar bpchar citext].include?(metadata.column(metadata.primary_key).type_name)
      end

      def boolean_primary_key?
        return false if explicitly_keyless_model?

        if batch_schema_cached?
          metadata = resolve_table_metadata
          pk = metadata&.primary_key
          return !pk.nil? && metadata.column(pk)&.type_name == "bool"
        end

        pk = @model.respond_to?(:primary_key) ? @model.primary_key : nil
        return false if pk.nil? || pk == false

        codec = @model.explicit_attribute_types[pk] if @model.respond_to?(:explicit_attribute_types)
        codec ||= @model.attribute_types[pk] if @model.respond_to?(:schema_loaded?) && @model.schema_loaded?
        return false unless codec

        (defined?(Types::BooleanCodec) && codec.is_a?(Types::BooleanCodec)) ||
          (codec.respond_to?(:type_name) && %w[bool boolean].include?(codec.type_name.to_s))
      end

      def exists_in_scope?
        return !limit(1).to_a.empty? unless @executor.is_a?(Executor)

        scope = offset_value ? self : except(:order, :distinct)
        manager = Executor.build_select_manager(scope.limit(1))
        # An expression can contain an ungrouped aggregate that returns a row even on empty input.
        preserve_projection = group_values.empty? && select_values.any? { |node| !node.is_a?(Arel::Attributes::Attribute) }
        if preserve_projection || (offset_value && distinct_value)
          manager = Arel::SelectManager.new(manager.as("existing_rows"))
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
        binds = ids.map { |id| finder_bind(pk, id, pk_type) }
        if binds.any? { |bind| nil_pk_bind?(bind) }
          raise RecordNotFound.new(
            "Couldn't find all #{model_label} records with primary key #{pk.inspect}",
            model: model_label,
            primary_key: pk,
            id: ids
          )
        end
        if pk_type == "citext"
          adapter = @executor.respond_to?(:adapter) ? @executor.adapter : nil
          pk_type = CitextKeys.new(adapter)
          pk_type.prepare(binds, &:value_before_type_cast)
        end
        binds = binds.uniq { |bind| normalize_pk_lookup(bind.value_before_type_cast, pk_type) }
        offset = offset_value || 0
        remaining = [binds.size - offset, 0].max
        expected_size = limit_value ? [limit_value, remaining].min : remaining
        return EMPTY_RESULT if expected_size.zero?

        records = if order_values.empty?
          # Existing filters must run before pagination. Otherwise a missing key
          # must not pull a later key into the requested window.
          filtered = !where_clause.empty? || !joins_values.empty? || !having_clause.empty?
          requested = filtered ? binds : binds.slice(offset, expected_size)
          relation = except(:limit, :offset).where(@table[pk].in(requested))
          ordered = find_in_request_order(relation, requested, pk, pk_type)
          filtered ? ordered.slice(offset, expected_size) || EMPTY_RESULT : ordered
        else
          # A SQL limit counts joined rows, including repeated primary keys.
          where(@table[pk].in(binds)).to_a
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

      def find_in_request_order(relation, binds, pk, pk_type)
        key_alias = finder_key_alias(pk)
        relation = relation.select(pk => key_alias) if key_alias
        records = relation.to_a
        if pk_type.is_a?(CitextKeys)
          pk_type.prepare(records) { |record| record.is_a?(Record) ? record.send(:attribute_fetch, key_alias || pk) : record.to_h.fetch(key_alias || pk) }
        end
        by_id = records.to_h do |record|
          if key_alias
            attributes = record.to_h
            key = normalize_pk_lookup(attributes.fetch(key_alias), pk_type)
            [key, Projection.new(attributes.except(key_alias))]
          else
            raw_key = record.is_a?(Record) ? record.send(:attribute_fetch, pk) : record.to_h.fetch(pk)
            [normalize_pk_lookup(raw_key, pk_type), record]
          end
        end
        binds.filter_map { |bind| by_id[normalize_pk_lookup(bind.value_before_type_cast, pk_type)] }
      end

      def finder_key_alias(pk)
        return if select_values.empty? || select_values.include?(@table[pk]) || select_values.include?(@table[Arel.star])

        names = select_values.filter_map do |node|
          case node
          when Arel::Nodes::As then extract_select_alias(node.right)
          when Arel::Attributes::Attribute then node.name.to_s
          end
        end
        name = "__vr_find_pk"
        name = name.succ while names.include?(name)
        name.to_sym
      end

      def normalize_pk_lookup(value, pk_type)
        return NAN_KEY_SENTINEL if ValueEquality.nan?(value) || (pk_type == "numeric" && value == "NaN")
        return [value].pack("g").unpack1("g") if pk_type == "float4" && value.is_a?(Float)
        return value unless value.is_a?(String)

        case pk_type
        when CitextKeys then pk_type.fold(value)
        when "bpchar" then value.sub(/ +\z/, "")
        else value
        end
      end

      def finder_bind(pk, id, pk_type = nil)
        # DecimalCodec accepts only finite inputs. PostgreSQL can bind NaN as text.
        if pk_type == "numeric" && (ValueEquality.nan?(id) || id == "NaN")
          return Arel::Nodes::BindParam.new(Arel::BindValue.new(name: pk, value: "NaN"))
        end
        return @predicate_builder.build_bind_attribute(pk, id) if @predicate_builder.respond_to?(:build_bind_attribute)

        Arel::Nodes::BindParam.new(Arel::BindValue.new(name: pk, value: id))
      end

      def nil_pk_equality?(predicate)
        return false unless predicate.is_a?(Arel::Nodes::Equality)

        right = predicate.right
        return true if right.nil?
        return true if right.is_a?(Arel::Nodes::Casted) && right.value.nil?
        return nil_pk_bind?(right) if right.is_a?(Arel::Nodes::BindParam)

        false
      end

      def nil_pk_bind?(bind_param)
        bind = bind_param.is_a?(Arel::Nodes::BindParam) ? bind_param.value : bind_param
        return true if bind.nil?
        return true if bind.respond_to?(:value_before_type_cast) && bind.value_before_type_cast.nil?
        return false if bind.respond_to?(:type) && defined?(Types) && Types.trusted_builtin_codec?(bind.type)

        bind.respond_to?(:value_for_database) && bind.value_for_database.nil?
      end

      def ordered_for_finder
        return self unless order_values.empty?

        order(finder_order_columns.to_h { |column| [column, :asc] })
      end

      def implicit_order_column
        @model.implicit_order_column if @model.respond_to?(:implicit_order_column)
      end

      def finder_order_columns
        column = implicit_order_column
        return [resolve_primary_key!] unless column

        [column, resolve_primary_key].compact.uniq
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
        if @executor.respond_to?(:schema_cache) && !@executor.schema_cache.nil?
          pk_override = @executor.respond_to?(:primary_key) ? @executor.primary_key : nil
          return @executor.schema_cache.fetch(@table.name, primary_key: pk_override)
        end

        if @model.respond_to?(:schema_cache) && !@model.schema_cache.nil?
          if @model.respond_to?(:table_metadata) && @model.respond_to?(:table_name) && @table.name == @model.table_name
            return @model.table_metadata
          end

          return @model.schema_cache.fetch(@table.name)
        end

        nil
      end
    end
  end
end
