# frozen_string_literal: true

require "value_record/arel"
require "value_record/associations/join_builder"
require "value_record/associations/preloader"
require "value_record/errors"
require "value_record/projection"
require "value_record/row_mapper"
require "value_record/schema"
require "value_record/types"

module ValueRecord
  class Relation
    class Executor
      EMPTY_BINDS = [].freeze
      EMPTY_RESULT = [].freeze
      EMPTY_SQL = ""
      STAR = Arel.star.freeze
      NULL_PREDICATE = Arel::Nodes::In.new(Arel::Nodes::SqlLiteral.new("1").freeze, [].freeze).freeze
      class PointTemplateCache
        CACHE_LIMIT = 32
        Entry = Data.define(:refs, :table_name, :has_explicit_types, :pk, :pk_codec, :find_sql, :first_sql, :take_sql)
        private_constant :CACHE_LIMIT, :Entry

        def initialize
          @entries = {}.freeze
          @mutex = Mutex.new
          @last_entry = nil
        end

        def with_find(model, table, metadata, registry, compiler)
          explicit_types = explicit_types_for(model)
          entry = @last_entry
          mapper = matched_entry_mapper(entry, model, table, metadata, registry, explicit_types)
          unless mapper
            entry, mapper = fetch_entry_with_types(model, table, metadata, registry, explicit_types)
            @last_entry = entry
          end
          return :missing_pk unless entry.pk && entry.pk_codec

          sql = entry.find_sql
          unless sql
            bind = Arel::Nodes::BindParam.new(Arel::BindValue.wrap(1, name: entry.pk))
            sql = compiler.compile(table.from.project(table[STAR]).where(table[entry.pk].eq(bind)).take(1)).sql
            entry, mapper = update_entry(model, table, metadata, registry) { |current| current.with(find_sql: sql) }
            @last_entry = entry
          end
          yield entry.pk, entry.pk_codec, entry.find_sql, mapper
        end

        def with_first(model, table, metadata, registry, compiler)
          explicit_types = explicit_types_for(model)
          entry = @last_entry
          mapper = matched_entry_mapper(entry, model, table, metadata, registry, explicit_types)
          unless mapper
            entry, mapper = fetch_entry_with_types(model, table, metadata, registry, explicit_types)
            @last_entry = entry
          end
          return :missing_pk unless entry.pk

          sql = entry.first_sql
          unless sql
            sql = compiler.compile(table.from.project(table[STAR]).order(table[entry.pk].asc).take(1)).sql
            entry, mapper = update_entry(model, table, metadata, registry) { |current| current.with(first_sql: sql) }
            @last_entry = entry
          end
          yield entry.first_sql, mapper
        end

        def with_take(model, table, metadata, registry, compiler)
          explicit_types = explicit_types_for(model)
          entry = @last_entry
          mapper = matched_entry_mapper(entry, model, table, metadata, registry, explicit_types)
          unless mapper
            entry, mapper = fetch_entry_with_types(model, table, metadata, registry, explicit_types)
            @last_entry = entry
          end
          sql = entry.take_sql
          unless sql
            sql = compiler.compile(table.from.project(table[STAR]).take(1)).sql
            entry, mapper = update_entry(model, table, metadata, registry) { |current| current.with(take_sql: sql) }
            @last_entry = entry
          end
          yield entry.take_sql, mapper
        end

        private

        def explicit_types_for(model)
          model.respond_to?(:explicit_attribute_types) ? model.explicit_attribute_types : nil
        end

        def cache_key(model, table, metadata, registry, explicit_types = explicit_types_for(model))
          [model.object_id, table.name, metadata.object_id, registry.object_id, explicit_types&.object_id].freeze
        end

        def matched_entry_mapper(entry, model, table, metadata, registry, explicit_types)
          return nil unless entry && entry.table_name == table.name

          refs = entry.refs
          return nil unless refs[:model].equal?(model) &&
            refs[:metadata].equal?(metadata) &&
            refs[:registry].equal?(registry)

          if entry.has_explicit_types
            return nil unless !explicit_types.nil? && refs[:explicit_types].equal?(explicit_types)
          else
            return nil unless explicit_types.nil?
          end

          refs[:mapper]
        end

        def fetch_entry_with_types(model, table, metadata, registry, explicit_types)
          key = cache_key(model, table, metadata, registry, explicit_types)
          cached = @entries[key]
          if (mapper = matched_entry_mapper(cached, model, table, metadata, registry, explicit_types))
            return [cached, mapper]
          end

          @mutex.synchronize do
            cached = @entries[key]
            if (mapper = matched_entry_mapper(cached, model, table, metadata, registry, explicit_types))
              return [cached, mapper]
            end

            entry, mapper = build_entry(model, table, metadata, registry, explicit_types)
            store_entry(key, entry)
            [entry, mapper]
          end
        end

        def update_entry(model, table, metadata, registry)
          explicit_types = explicit_types_for(model)
          key = cache_key(model, table, metadata, registry, explicit_types)
          @mutex.synchronize do
            cached = @entries[key]
            current, mapper = if (matched = matched_entry_mapper(cached, model, table, metadata, registry, explicit_types))
              [cached, matched]
            else
              build_entry(model, table, metadata, registry, explicit_types)
            end
            updated = yield(current)
            store_entry(key, updated)
            [updated, mapper]
          end
        end

        def build_entry(model, table, metadata, registry, explicit_types)
          pk = metadata.primary_key
          pk_col = pk ? metadata.column(pk) : nil
          pk_codec = pk_col ? Types.codec_for_model_column(model, pk_col, registry) : nil
          mapper = RowMapper.cached(model:, table_metadata: metadata, registry:, mode: :record)
          refs = ObjectSpace::WeakMap.new
          refs[:model] = model
          refs[:metadata] = metadata
          refs[:registry] = registry
          refs[:explicit_types] = explicit_types unless explicit_types.nil?
          refs[:mapper] = mapper
          entry = Entry.new(
            refs:,
            table_name: table.name,
            has_explicit_types: !explicit_types.nil?,
            pk:,
            pk_codec:,
            find_sql: nil,
            first_sql: nil,
            take_sql: nil
          )
          [entry, mapper]
        end

        def store_entry(key, entry)
          next_entries = if @entries.size >= CACHE_LIMIT
            @entries.select { |_, existing| existing.refs[:model] && existing.refs[:metadata] && existing.refs[:mapper] }
          else
            @entries.dup
          end
          next_entries.clear if next_entries.size >= CACHE_LIMIT
          next_entries[key] = entry
          @entries = next_entries.freeze
          entry
        end
      end
      private_constant :EMPTY_BINDS, :EMPTY_RESULT, :EMPTY_SQL, :NULL_PREDICATE, :PointTemplateCache, :STAR

      attr_reader :model, :adapter, :schema_cache, :type_registry, :primary_key

      def self.build_select_manager(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end

        relation.validate_lock!
        table = relation.table
        manager = Arel::SelectManager.new(table)
        projections = relation.select_values.empty? ? [table[STAR]] : relation.select_values
        manager.project(*projections)
        Associations::JoinBuilder.apply(manager, table, relation.joins_values)
        manager.distinct(true) if relation.distinct_value == true
        if relation.null_relation?
          manager.where(NULL_PREDICATE)
        elsif !relation.where_clause.empty?
          manager.where(relation.where_clause.ast)
        end
        manager.group(*relation.group_values) unless relation.group_values.empty?
        manager.having(relation.having_clause.ast) unless relation.having_clause.empty?
        manager.order(*relation.order_values) unless relation.order_values.empty?
        manager.take(relation.limit_value) unless relation.limit_value.nil?
        manager.skip(relation.offset_value) unless relation.offset_value.nil?
        manager.lock(Arel.sql(relation.lock_value)) if relation.lock_value
        manager
      end

      def self.compile(relation, quoter: Arel::Quoter.default)
        Arel::Compiler.compile(build_select_manager(relation), quoter: quoter, bind_casted_literals: true)
      end

      def self.to_sql(relation, quoter: Arel::Quoter.default)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_SQL if relation.null_relation?

        compile(relation, quoter: quoter).sql
      end

      def initialize(model:, adapter:, schema_cache: nil, type_registry: Types.default_registry, primary_key: nil, quoter: Arel::Quoter.default)
        unless adapter.respond_to?(:execute)
          raise ArgumentError, "adapter must respond to #execute"
        end

        resolved_cache = schema_cache.nil? ? Schema::Cache.for_adapter(adapter) : schema_cache
        unless resolved_cache.respond_to?(:fetch)
          raise ArgumentError, "schema_cache must respond to #fetch"
        end
        unless type_registry.respond_to?(:for_column) && type_registry.respond_to?(:resolve!)
          raise ArgumentError, "type_registry must respond to #for_column and #resolve!"
        end

        @model = model
        @adapter = adapter
        @schema_cache = resolved_cache
        @type_registry = type_registry
        @primary_key = primary_key
        @compiler = quoter.equal?(Arel::Quoter.default) ? Arel::Compiler.relation_default : Arel::Compiler.new(quoter: quoter, bind_casted_literals: true)
        @point_templates = PointTemplateCache.new
        freeze
      end

      def compile(relation)
        if @compiler.equal?(Arel::Compiler.relation_default) &&
            relation.joins_values.empty? &&
            relation.group_values.empty? &&
            relation.having_clause.empty? &&
            relation.lock_value.nil? &&
            !relation.null_relation?
          compiled = compile_simple_relation(relation)
          return compiled if compiled
        end

        @compiler.compile(self.class.build_select_manager(relation))
      end

      def compile_manager(manager)
        @compiler.compile(manager)
      end

      def to_sql(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_SQL if relation.null_relation?

        compile(relation).sql
      end

      def call(relation)
        unless relation.is_a?(Relation)
          raise ArgumentError, "relation must be a ValueRecord::Relation"
        end
        return EMPTY_RESULT if relation.null_relation?

        eager_loads = EagerLoadSpec.combine(relation.preload_values, relation.includes_values)
        validate_static_eager_load_projection!(relation) unless eager_loads.empty?

        compiled = compile(relation)
        metadata = table_metadata(relation)
        validate_eager_load_columns!(relation, metadata) unless eager_loads.empty?

        mode = projection_mode(relation)
        target_model = relation.model || @model
        mapper = RowMapper.cached(
          model: target_model,
          table_metadata: metadata,
          registry: @type_registry,
          mode: mode
        )
        if !eager_loads.empty? && mode == :record && @adapter.respond_to?(:execute_raw)
          raw_result = execute_mapped_raw_rows(
            compiled.sql,
            compiled.binds,
            mapper,
            preparable: compiled.preparable?,
            relation:, metadata:, mode:
          )
          if raw_result
            raw_kind, layout_or_members, raw_rows = raw_result
            return EMPTY_RESULT if raw_rows.empty?

            return Associations::Preloader.preload_from_raw_rows(target_model, raw_kind, layout_or_members, raw_rows, eager_loads)
          end
        end

        records = execute_mapped(
          compiled.sql,
          compiled.binds,
          mapper,
          preparable: compiled.preparable?,
          relation:, metadata:, mode:
        )

        return records if eager_loads.empty? || records.empty?

        if records.any?(Projection)
          raise ArgumentError, "cannot use includes or preload with a partial select projection"
        end

        Associations::Preloader.preload(records, eager_loads)
      end

      def execute_find_by_pk(relation, id)
        metadata = table_metadata(relation)
        target_model = relation.model || @model
        @point_templates.with_find(target_model, relation.table, metadata, @type_registry, @compiler) do |pk, pk_codec, find_sql, mapper|
          bound = begin
            if pk_codec.respond_to?(:unboundable?)
              cast, type = Types.prepare_bind(pk_codec, id, field: pk)
              return nil if cast.nil? || pk_codec.unboundable?(cast)

              Arel::BindValue.serialize_value(type, cast, pk)
            else
              Types.serialize_once(pk_codec, id, field: pk)
            end
          rescue Types::RangeError
            return nil
          end
          return nil if bound.nil?

          execute_mapped_first(find_sql, [bound], mapper, preparable: true, relation:, metadata:)
        end
      end

      def execute_first(relation)
        metadata = table_metadata(relation)
        target_model = relation.model || @model
        @point_templates.with_first(target_model, relation.table, metadata, @type_registry, @compiler) do |first_sql, mapper|
          execute_mapped_first(first_sql, EMPTY_BINDS, mapper, preparable: true, relation:, metadata:)
        end
      end

      def execute_take(relation)
        metadata = table_metadata(relation)
        target_model = relation.model || @model
        @point_templates.with_take(target_model, relation.table, metadata, @type_registry, @compiler) do |take_sql, mapper|
          execute_mapped_first(take_sql, EMPTY_BINDS, mapper, preparable: true, relation:, metadata:)
        end
      end

      private

      def compile_simple_relation(relation)
        table = relation.table
        return nil unless table.instance_of?(Arel::Table) && table.table_alias.nil? && !table.name.is_a?(Arel::Nodes::Node)

        quoter = Arel::Quoter.default
        quoted_table = quoter.quote_table_name(table.name)
        sql = (relation.distinct_value == true) ? +"SELECT DISTINCT " : +"SELECT "

        selects = relation.select_values
        if selects.empty?
          sql << quoted_table << ".*"
        else
          i = 0
          len = selects.length
          while i < len
            node = selects[i]
            return nil unless node.instance_of?(Arel::Attributes::Attribute) && node.relation.equal?(table)

            sql << ", " unless i == 0
            sql << quoted_table << "." << quoter.quote_column_name(node.name)
            i += 1
          end
        end

        sql << " FROM " << quoted_table

        binds = nil
        untrusted_binds = false
        predicates = relation.where_clause.predicates
        unless predicates.empty?
          sql << " WHERE "
          i = 0
          len = predicates.length
          while i < len
            sql << " AND " unless i == 0
            pred = predicates[i]
            case pred
            when Arel::Nodes::Equality
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " = ", " IS NULL", binds ||= [])
            when Arel::Nodes::NotEqual
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " != ", " IS NOT NULL", binds ||= [])
            when Arel::Nodes::GreaterThan
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " > ", nil, binds ||= [])
            when Arel::Nodes::GreaterThanOrEqual
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " >= ", nil, binds ||= [])
            when Arel::Nodes::LessThan
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " < ", nil, binds ||= [])
            when Arel::Nodes::LessThanOrEqual
              res = append_simple_comparison(sql, pred, table, quoted_table, quoter, " <= ", nil, binds ||= [])
            when Arel::Nodes::Between
              res = append_simple_between(sql, pred, table, quoted_table, quoter, binds ||= [])
            else
              return nil
            end
            return nil unless res

            untrusted_binds = true if res.equal?(:untrusted)
            i += 1
          end
        end

        orders = relation.order_values
        unless orders.empty?
          sql << " ORDER BY "
          i = 0
          len = orders.length
          while i < len
            sql << ", " unless i == 0
            ord = orders[i]
            if ord.instance_of?(Arel::Nodes::Ascending) && ord.expr.instance_of?(Arel::Attributes::Attribute) && ord.expr.relation.equal?(table)
              sql << quoted_table << "." << quoter.quote_column_name(ord.expr.name) << " ASC"
            elsif ord.instance_of?(Arel::Nodes::Descending) && ord.expr.instance_of?(Arel::Attributes::Attribute) && ord.expr.relation.equal?(table)
              sql << quoted_table << "." << quoter.quote_column_name(ord.expr.name) << " DESC"
            else
              return nil
            end
            i += 1
          end
        end

        unless relation.limit_value.nil?
          sql << " LIMIT " << relation.limit_value.to_s
        end
        unless relation.offset_value.nil?
          sql << " OFFSET " << relation.offset_value.to_s
        end

        frozen_sql = sql.freeze
        frozen_binds = (binds.nil? || binds.empty?) ? EMPTY_BINDS : binds.freeze
        if untrusted_binds
          Arel::CompiledQuery.new(sql: frozen_sql, binds: frozen_binds, preparable: true)
        else
          Arel::CompiledQuery.from_trusted(frozen_sql, frozen_binds, true)
        end
      end

      def append_simple_between(sql, pred, table, quoted_table, quoter, binds)
        left = pred.left
        right = pred.right
        return false unless left.instance_of?(Arel::Attributes::Attribute) && left.relation.equal?(table)
        return false unless right.instance_of?(Arel::Nodes::And) && right.children.length == 2

        lo = right.children[0]
        hi = right.children[1]
        return false unless lo.instance_of?(Arel::Nodes::BindParam) && hi.instance_of?(Arel::Nodes::BindParam)

        lo_bv = lo.value
        hi_bv = hi.value
        return false unless lo_bv.instance_of?(Arel::BindValue) && hi_bv.instance_of?(Arel::BindValue)
        return false if lo_bv.unboundable? || hi_bv.unboundable?

        lo_val = lo_bv.value_for_database
        hi_val = hi_bv.value_for_database
        binds << lo_val
        lo_idx = binds.length
        binds << hi_val
        hi_idx = binds.length
        sql << quoted_table << "." << quoter.quote_column_name(left.name) << " BETWEEN $" << lo_idx.to_s << " AND $" << hi_idx.to_s
        (simple_trusted_bind?(lo_val, lo_bv.type) && simple_trusted_bind?(hi_val, hi_bv.type)) ? true : :untrusted
      end

      def simple_trusted_bind?(val, type)
        val.nil? || val.equal?(true) || val.equal?(false) || val.is_a?(Integer) || val.is_a?(Float) ||
          (val.instance_of?(String) && val.frozen? && Types.trusted_builtin_codec?(type))
      end

      def append_simple_comparison(sql, pred, table, quoted_table, quoter, op, null_op, binds)
        left = pred.left
        return false unless left.instance_of?(Arel::Attributes::Attribute) && left.relation.equal?(table)

        right = pred.right
        if right.nil? || (right.instance_of?(Arel::Nodes::Casted) && right.value.nil?)
          return false unless null_op

          sql << quoted_table << "." << quoter.quote_column_name(left.name) << null_op
          return true
        end

        return false unless right.instance_of?(Arel::Nodes::BindParam)

        bv = right.value
        return false unless bv.instance_of?(Arel::BindValue)
        return false if bv.unboundable?

        val = bv.value_for_database
        binds << val
        sql << quoted_table << "." << quoter.quote_column_name(left.name) << op << "$" << binds.length.to_s
        simple_trusted_bind?(val, bv.type) || :untrusted
      end

      def execute_mapped_first(sql, binds, mapper, relation:, metadata:, preparable: false)
        if @adapter.respond_to?(:execute_raw)
          model = relation.model || @model
          @adapter.execute_raw(sql, binds, category: :select, preparable:) do |pg_result|
            if table_changed?(relation, metadata, pg_result)
              @adapter.mark_search_path_dirty! if @adapter.respond_to?(:mark_search_path_dirty!)
              mapper = reloaded_mapper(relation.table.name, model, :record)
            end
            mapper.map_pg_first(pg_result)
          rescue IncompleteRecordError
            reloaded_mapper(relation.table.name, model).map_pg_first(pg_result)
          end
        else
          execute_mapped(sql, binds, mapper, relation:, metadata:, preparable:).first
        end
      end

      def table_metadata(relation)
        @schema_cache.fetch(relation.table.name, primary_key: @primary_key)
      end

      def execute_mapped_raw_rows(sql, binds, mapper, relation:, metadata:, preparable: false, mode: :record)
        reload_table = relation.table.name if mode == :record
        model = relation.model || @model
        @adapter.execute_raw(sql, binds, category: :select, preparable:) do |pg_result|
          if table_changed?(relation, metadata, pg_result)
            @adapter.mark_search_path_dirty! if @adapter.respond_to?(:mark_search_path_dirty!)
            mapper = reloaded_mapper(relation.table.name, model, mode)
          end
          mapper.map_pg_raw_rows(pg_result)
        rescue IncompleteRecordError
          raise unless reload_table

          reloaded_mapper(reload_table, model).map_pg_raw_rows(pg_result)
        end
      end

      def execute_mapped(sql, binds, mapper, relation:, metadata:, preparable: false, mode: :record)
        reload_table = relation.table.name if mode == :record
        model = relation.model || @model
        if @adapter.respond_to?(:execute_raw)
          @adapter.execute_raw(sql, binds, category: :select, preparable:) do |pg_result|
            if table_changed?(relation, metadata, pg_result)
              @adapter.mark_search_path_dirty! if @adapter.respond_to?(:mark_search_path_dirty!)
              mapper = reloaded_mapper(relation.table.name, model, mode)
            end
            mapper.map_pg_result(pg_result)
          rescue IncompleteRecordError
            raise unless reload_table

            reloaded_mapper(reload_table, model).map_pg_result(pg_result)
          end
        else
          result = @adapter.execute(sql, binds, category: :select)
          begin
            mapper.map(result)
          rescue IncompleteRecordError
            raise unless reload_table

            reloaded_mapper(reload_table, model).map(result)
          end
        end
      end

      # Raw connection commands bypass the adapter. The result identifies its source
      # without another query, except for expressions, joins and views.
      def table_changed?(relation, metadata, result)
        return false unless metadata.oid && relation.joins_values.empty? && !metadata.view?
        return false if relation.table.name.to_s.include?(".") || result.nfields.zero?

        oid = result.ftable(0)
        oid.positive? && oid != metadata.oid
      end

      def reloaded_mapper(table_name, model, mode = :record)
        fresh_metadata = @schema_cache.reload(table_name, primary_key: @primary_key)
        RowMapper.cached(
          model: model,
          table_metadata: fresh_metadata,
          registry: @type_registry,
          mode:
        )
      end

      def validate_static_eager_load_projection!(relation)
        selects = relation.select_values
        return if selects.empty? || full_table_wildcard?(relation, selects)

        valid = selects.all? do |node|
          node.is_a?(Arel::Attributes::Attribute) &&
            node.relation == relation.table &&
            node.name.to_s != "*"
        end
        return if valid

        raise ArgumentError,
          "cannot use includes or preload with a partial or custom select projection; " \
          "select full #{relation.table.name} records instead"
      end

      def validate_eager_load_columns!(relation, metadata)
        selects = relation.select_values
        return if selects.empty? || full_table_wildcard?(relation, selects)

        selected = selects.map { |node| node.name.to_sym }
        expected = metadata.columns.map(&:name)
        return if selected.uniq.size == selected.size &&
          selected.size == expected.size &&
          selected.all? { |name| metadata.column(name) }

        raise ArgumentError,
          "cannot use includes or preload with a partial select projection; " \
          "select full #{relation.table.name} records instead"
      end

      def projection_mode(relation)
        selects = relation.select_values
        return :record if selects.empty? || full_table_wildcard?(relation, selects)
        return :auto if direct_table_columns_only?(relation, selects)

        :projection
      end

      def direct_table_columns_only?(relation, selects)
        selects.all? do |node|
          node.is_a?(Arel::Attributes::Attribute) &&
            node.relation == relation.table &&
            node.name.to_s != "*"
        end
      end

      def full_table_wildcard?(relation, selects)
        return false unless selects.one?

        node = selects.first
        node.is_a?(Arel::Attributes::Attribute) &&
          node.relation == relation.table &&
          node.name.to_s == "*"
      end
    end
  end
end
