# frozen_string_literal: true

require "value_record/record"
require "value_record/relation/finder_methods"

module ValueRecord
  module Associations
    class Preloader
      NUMERIC_TYPES = %w[int2 int4 int8 numeric float4 float8].freeze
      TEXT_TYPES = %w[text varchar bpchar].freeze
      ANY_ARRAY_TYPES = {
        "int2" => ["int2[]", false, "smallint"].freeze,
        "int4" => ["int4[]", false, "integer"].freeze,
        "int8" => ["int8[]", false, "bigint"].freeze,
        "bool" => ["bool[]", false, "boolean"].freeze,
        "float4" => ["float4[]", false, "real"].freeze,
        "float8" => ["float8[]", false, "double precision"].freeze,
        "numeric" => ["numeric[]", false, "numeric"].freeze,
        "uuid" => ["uuid[]", false, "uuid"].freeze,
        "text" => ["text[]", true, "text"].freeze,
        "varchar" => ["varchar[]", true, "character varying"].freeze,
        "date" => ["date[]", true, "date"].freeze,
        "timestamp" => ["timestamp[]", true, "timestamp without time zone"].freeze,
        "timestamptz" => ["timestamptz[]", true, "timestamp with time zone"].freeze
      }.freeze
      DEFAULT_BATCH_SIZE = 1_000
      NAN_KEY_SENTINEL = Object.new.freeze
      EMPTY_COLLECTION = [].freeze
      EMPTY_PLAN = [].freeze
      SpecNode = Struct.new(:leaf, :children)
      PlanNode = Data.define(:reflection, :children)
      AnyQuerySpec = Data.define(:adapter, :sql, :bind, :mapper, :target_class, :executor, :table_name)
      PreparedNode = Struct.new(:node, :keys, :distinct_keys, :equivalence, :any_spec)
      private_constant :NUMERIC_TYPES, :TEXT_TYPES, :ANY_ARRAY_TYPES, :DEFAULT_BATCH_SIZE,
        :NAN_KEY_SENTINEL, :EMPTY_COLLECTION, :EMPTY_PLAN, :SpecNode, :PlanNode, :AnyQuerySpec, :PreparedNode

      def self.preload(records, associations, batch_size: DEFAULT_BATCH_SIZE)
        new(batch_size:).preload(records, associations)
      end

      def self.preload_from_raw_rows(model, raw_kind, layout_or_members, raw_rows, associations, batch_size: DEFAULT_BATCH_SIZE)
        new(batch_size:).preload_from_raw_rows(model, raw_kind, layout_or_members, raw_rows, associations)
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

      def preload_from_raw_rows(model, raw_kind, layout_or_members, raw_rows, associations)
        spec_tree = normalize_spec(associations)
        return EMPTY_COLLECTION if raw_rows.empty?

        plan = build_plan(model, spec_tree)
        len = raw_rows.length
        if plan.empty?
          if raw_kind == :values
            layout = layout_or_members
            return Array.new(len) { |i| model.send(:hydrate_values_fast, raw_rows[i], layout, persisted: true) }.freeze
          end
          return raw_rows.map { |hash| model.send(:hydrate_trusted, hash, persisted: true, members: layout_or_members) }.freeze
        end

        loaded = Array.new(len) { {} }
        execute_plan_nodes(raw_rows, plan, loaded, source_kind: raw_kind, source_layout: (raw_kind == :values) ? layout_or_members : nil)

        result = Array.new(len)
        i = 0
        if raw_kind == :values
          layout = layout_or_members
          init_method = layout.init_method
          while i < len
            rec = model.allocate
            rec.send(init_method, raw_rows[i], layout, true, loaded[i].freeze)
            result[i] = rec
            i += 1
          end
        else
          members = layout_or_members
          while i < len
            result[i] = model.send(:hydrate_trusted, raw_rows[i], persisted: true, loaded_associations: loaded[i].freeze, members:)
            i += 1
          end
        end
        result.freeze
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
          if !node.children.empty? && alternate_table?(reflection, reflection.target_class)
            raise InvalidAssociationError, "cannot preload through #{model}.#{name} because it returns projections"
          end
          children = node.children.empty? ? EMPTY_PLAN : build_plan(reflection.target_class, node.children)
          PlanNode.new(reflection:, children:)
        end.freeze
      end

      def preload_plan(records, model, plan)
        return records.dup.freeze if plan.empty?

        loaded = Array.new(records.size) { {} }
        execute_plan_nodes(records, plan, loaded, source_kind: :records, source_layout: nil)

        len = records.length
        result = Array.new(len)
        i = 0
        while i < len
          record = records[i]
          existing = record.loaded_associations
          additions = loaded[i]
          merged = existing.empty? ? additions.freeze : existing.merge(additions).freeze
          result[i] = model.send(:with_trusted_loaded_associations, record, merged)
          i += 1
        end
        result.freeze
      end

      def execute_plan_nodes(sources, plan, loaded, source_kind:, source_layout:)
        if plan.length >= 2
          prepared = plan.map { |node| prepare_node(sources, node, loaded, source_kind:, source_layout:) }
          # Group eligible single-batch = ANY siblings sharing one pipelining Adapter.
          by_adapter = {}
          prepared.each_with_index do |entry, idx|
            next unless entry&.any_spec&.adapter&.respond_to?(:execute_raw_pipeline)

            (by_adapter[entry.any_spec.adapter] ||= []) << idx
          end

          pipelined_rows = {}
          by_adapter.each do |adapter, indices|
            next unless indices.length >= 2

            queries = indices.map do |idx|
              spec = prepared[idx].any_spec
              [spec.sql, [spec.bind], true, :select]
            end
            mapped_list = adapter.execute_raw_pipeline(queries) do |pg_result, q_idx|
              spec = prepared[indices[q_idx]].any_spec
              map_any_pg_result(spec, pg_result)
            end
            indices.each_with_index do |orig_idx, q_idx|
              pipelined_rows[orig_idx] = mapped_list[q_idx]
            end
          end

          prepared.each_with_index do |entry, idx|
            next unless entry

            if pipelined_rows.key?(idx)
              attach_fetched_rows(entry.node, entry.keys, entry.equivalence, pipelined_rows[idx], loaded)
            elsif entry.any_spec
              rows = execute_any_query(entry.any_spec)
              attach_fetched_rows(entry.node, entry.keys, entry.equivalence, rows, loaded)
            else
              load_prepared_node(entry, loaded)
            end
          end
          return
        end

        plan.each do |node|
          entry = prepare_node(sources, node, loaded, source_kind:, source_layout:)
          next unless entry

          if entry.any_spec
            rows = execute_any_query(entry.any_spec)
            attach_fetched_rows(entry.node, entry.keys, entry.equivalence, rows, loaded)
          else
            load_prepared_node(entry, loaded)
          end
        end
      end

      def prepare_node(sources, node, loaded, source_kind:, source_layout:)
        reflection = node.reflection
        owner_key = reflection.owner_key
        len = sources.length
        keys = Array.new(len)
        non_nil_keys = []
        i = 0
        if source_kind == :values
          key_idx = source_layout.member_index.fetch(owner_key)
          while i < len
            val = sources[i][key_idx]
            keys[i] = val
            non_nil_keys << val unless val.nil?
            i += 1
          end
        elsif source_kind == :hashes
          while i < len
            val = sources[i].fetch(owner_key)
            keys[i] = val
            non_nil_keys << val unless val.nil?
            i += 1
          end
        else
          while i < len
            src = sources[i]
            val = src.is_a?(Record) ? src.send(:attribute_fetch, owner_key) : src.to_h.fetch(owner_key)
            keys[i] = val
            non_nil_keys << val unless val.nil?
            i += 1
          end
        end

        if non_nil_keys.empty?
          default_val = reflection.has_many? ? EMPTY_COLLECTION : nil
          rname = reflection.name
          i = 0
          while i < len
            loaded[i][rname] = default_val
            i += 1
          end
          return nil
        end

        target_key = reflection.target_key
        equivalence = join_key_equivalence(reflection, owner_key, target_key, non_nil_keys)
        distinct_keys = if equivalence.nil?
          dedup_plain_keys(non_nil_keys)
        else
          non_nil_keys.uniq { |key| normalize_join_key(key, equivalence) }
        end

        any_spec = if equivalence.nil? && distinct_keys.length <= @batch_size
          build_any_query_spec(reflection, target_key, distinct_keys)
        end

        PreparedNode.new(node, keys, distinct_keys, equivalence, any_spec)
      end

      def dedup_plain_keys(keys)
        seen = {}
        out = []
        i = 0
        len = keys.length
        while i < len
          k = keys[i]
          unless seen.key?(k)
            seen[k] = true
            out << k
          end
          i += 1
        end
        out
      end

      def build_any_query_spec(reflection, target_key, distinct_keys)
        target_class = queryable_target_class(reflection)
        return nil if alternate_table?(reflection, target_class) || !reflection.order.empty?
        # The query below is written by hand. A model can override `all` to limit
        # its rows, for example to one tenant, and then its own relation must run.
        return nil unless target_class.respond_to?(:all) && target_class.all.send(:unrestricted?)

        executor = target_class.respond_to?(:query_executor) ? target_class.query_executor : nil
        return nil unless executor.is_a?(Relation::Executor)

        adapter = executor.adapter
        return nil unless adapter.respond_to?(:execute_raw)
        return nil if distinct_keys.any? { |k| ValueEquality.nan?(k) }

        metadata = executor.schema_cache.fetch(reflection.table_name, primary_key: executor.primary_key)
        col = metadata.column(target_key)
        return nil unless col

        type_info = ANY_ARRAY_TYPES[col.type_name]
        return nil unless type_info
        return nil unless col.base_sql_type.nil? || col.base_sql_type == type_info[2]

        codec = Types.codec_for_model_column(target_class, col, executor.type_registry)
        return nil unless Types.trusted_builtin_codec?(codec)

        array_bind = encode_any_array(distinct_keys, codec, target_key, type_info[1])
        quoter = Arel::Quoter.default
        quoted_table = quoter.quote_table_name(reflection.table_name)
        quoted_col = quoter.quote_column_name(target_key)
        sql = +"SELECT " << quoted_table << ".* FROM " << quoted_table <<
          " WHERE " << quoted_table << "." << quoted_col << " = ANY($1::" << type_info[0] << ")"
        if reflection.has_many?
          order_pk = target_primary_key(reflection, target_class)
          sql << " ORDER BY " << quoted_table << "." << quoter.quote_column_name(order_pk) << " ASC" if order_pk
        end
        mapper = RowMapper.cached(model: target_class, table_metadata: metadata, registry: executor.type_registry, mode: :record)
        AnyQuerySpec.new(
          adapter:,
          sql: sql.freeze,
          bind: array_bind,
          mapper:,
          target_class:,
          executor:,
          table_name: reflection.table_name
        )
      rescue Schema::SchemaError, ConfigurationError, Types::UnknownTypeError
        nil
      end

      def encode_any_array(keys, codec, field_name, quote_elem)
        buf = +"{"
        i = 0
        len = keys.length
        if quote_elem
          while i < len
            buf << "," unless i == 0
            serialized = codec.serialize(keys[i], field: field_name)
            if serialized.nil?
              buf << "NULL"
            else
              str = serialized.is_a?(String) ? serialized : serialized.to_s
              buf << '"'
              buf << if str.include?("\\") || str.include?('"')
                str.gsub("\\") { "\\\\" }.gsub('"') { '\"' }
              else
                str
              end
              buf << '"'
            end
            i += 1
          end
        else
          while i < len
            buf << "," unless i == 0
            serialized = codec.serialize(keys[i], field: field_name)
            buf << if serialized.nil?
              "NULL"
            elsif serialized.equal?(true)
              "t"
            elsif serialized.equal?(false)
              "f"
            elsif serialized.is_a?(String)
              serialized
            else
              serialized.to_s
            end
            i += 1
          end
        end
        buf << "}"
      end

      def execute_any_query(spec)
        spec.adapter.execute_raw(spec.sql, [spec.bind], category: :select, preparable: true) do |pg_result|
          map_any_pg_result(spec, pg_result)
        end
      end

      def map_any_pg_result(spec, pg_result)
        spec.mapper.map_pg_result(pg_result)
      rescue IncompleteRecordError
        fresh = spec.executor.schema_cache.reload(spec.table_name, primary_key: spec.executor.primary_key)
        RowMapper.cached(
          model: spec.target_class,
          table_metadata: fresh,
          registry: spec.executor.type_registry,
          mode: :record
        ).map_pg_result(pg_result)
      end

      def attach_fetched_rows(node, keys, equivalence, rows, loaded)
        reflection = node.reflection
        target_key = reflection.target_key
        rname = reflection.name
        child_plan = node.children

        if reflection.has_many?
          unless child_plan.empty? || rows.empty?
            rows = preload_plan(rows, reflection.target_class, child_plan)
          end

          grouped = {}
          i = 0
          len = rows.length
          while i < len
            child = rows[i]
            k = child.is_a?(Record) ? child.send(:attribute_fetch, target_key) : child.to_h.fetch(target_key)
            lookup = equivalence.nil? ? k : normalize_join_key(k, equivalence)
            (grouped[lookup] ||= []) << child
            i += 1
          end
          grouped.each_value(&:freeze)

          i = 0
          klen = keys.length
          while i < klen
            key = keys[i]
            if key.nil?
              loaded[i][rname] = EMPTY_COLLECTION
            else
              lookup = equivalence.nil? ? key : normalize_join_key(key, equivalence)
              loaded[i][rname] = grouped.fetch(lookup, EMPTY_COLLECTION)
            end
            i += 1
          end
        else
          index = {}
          target_class = reflection.target_class
          i = 0
          len = rows.length
          while i < len
            target = rows[i]
            k = target.is_a?(Record) ? target.send(:attribute_fetch, target_key) : target.to_h.fetch(target_key)
            lookup = equivalence.nil? ? k : normalize_join_key(k, equivalence)
            if index.key?(lookup)
              error = reflection.has_one? ? AmbiguousHasOneError : InvalidAssociationError
              raise error, "multiple #{target_class} rows for #{reflection.owner_class}.#{rname}"
            end
            index[lookup] = target
            i += 1
          end

          unless child_plan.empty? || index.empty?
            preloaded = preload_plan(index.values, target_class, child_plan)
            index = index.keys.zip(preloaded).to_h
          end

          i = 0
          klen = keys.length
          while i < klen
            key = keys[i]
            if key.nil?
              loaded[i][rname] = nil
            else
              lookup = equivalence.nil? ? key : normalize_join_key(key, equivalence)
              loaded[i][rname] = index[lookup]
            end
            i += 1
          end
        end
      end

      def load_prepared_node(entry, loaded)
        node = entry.node
        reflection = node.reflection
        owner_key = reflection.owner_key
        target_key = reflection.target_key
        if reflection.has_many?
          load_collection(reflection, owner_key, target_key, entry.keys, entry.distinct_keys, entry.equivalence, node.children, loaded)
        else
          load_singular(reflection, owner_key, target_key, entry.keys, entry.distinct_keys, entry.equivalence, node.children, loaded)
        end
      end

      def load_collection(reflection, owner_key, target_key, keys, distinct_keys, equivalence, child_plan, loaded)
        children = fetch_collection_targets(reflection, target_key, distinct_keys, equivalence)
        unless child_plan.empty? || children.empty?
          children = preload_plan(children, reflection.target_class, child_plan)
        end

        equivalence ||= join_key_equivalence(reflection, owner_key, target_key, keys) unless children.empty?
        if equivalence.is_a?(CitextKeys)
          equivalence.prepare(children) { |child| child.to_h.fetch(target_key) }
        end
        grouped = {}
        children.each do |child|
          lookup = normalize_join_key(child.to_h.fetch(target_key), equivalence)
          (grouped[lookup] ||= []) << child
        end
        grouped.each_value(&:freeze)

        keys.each_with_index do |key, i|
          lookup = normalize_join_key(key, equivalence)
          loaded[i][reflection.name] = key.nil? ? EMPTY_COLLECTION : grouped.fetch(lookup, EMPTY_COLLECTION)
        end
      end

      def load_singular(reflection, owner_key, target_key, keys, distinct_keys, equivalence, child_plan, loaded)
        index, equivalence = targets_by_key(reflection, owner_key, target_key, distinct_keys, equivalence)
        unless child_plan.empty? || index.empty?
          preloaded = preload_plan(index.values, reflection.target_class, child_plan)
          index = index.keys.zip(preloaded).to_h
        end

        keys.each_with_index do |key, i|
          lookup = normalize_join_key(key, equivalence)
          loaded[i][reflection.name] = key.nil? ? nil : index[lookup]
        end
      end

      def fetch_collection_targets(reflection, target_key, keys, equivalence)
        return EMPTY_COLLECTION if keys.empty?

        target_class = queryable_target_class(reflection)
        base_relation = target_relation(reflection, target_class)
        order_pk = target_primary_key(reflection, target_class)

        fetched = []
        keys.each_slice(@batch_size) do |batch|
          relation = target_batch(base_relation, reflection, target_key, batch, equivalence)
          relation = relation.order(*reflection.order) unless reflection.order.empty?
          relation = relation.order(order_pk => :asc) if order_pk
          fetched.concat(relation.to_a)
        end
        fetched
      end

      def targets_by_key(reflection, owner_key, target_key, keys, equivalence)
        return [{}, equivalence] if keys.empty?

        target_class = queryable_target_class(reflection)
        base_relation = target_relation(reflection, target_class)
        index = {}
        keys.each_slice(@batch_size) do |batch|
          rows = target_batch(base_relation, reflection, target_key, batch, equivalence).to_a
          if equivalence.nil? && !rows.empty?
            equivalence = join_key_equivalence(reflection, owner_key, target_key, keys)
          end
          if equivalence.is_a?(CitextKeys)
            equivalence.prepare(rows) { |target| target.to_h.fetch(target_key) }
          end
          rows.each do |target|
            key = normalize_join_key(target.to_h.fetch(target_key), equivalence)
            if index.key?(key)
              error = reflection.has_one? ? AmbiguousHasOneError : InvalidAssociationError
              raise error, "multiple #{target_class} rows for #{reflection.owner_class}.#{reflection.name}"
            end
            index[key] = target
          end
        end
        [index, equivalence]
      end

      def join_key_equivalence(reflection, owner_key, target_key, keys)
        owner_type = safe_column_type(reflection.owner_class, owner_key)
        target_type = safe_column_type(reflection.target_class, target_key, table_name: reflection.table_name)
        return :array if target_type&.start_with?("_")

        if owner_type != target_type && NUMERIC_TYPES.include?(owner_type) && NUMERIC_TYPES.include?(target_type)
          return :float4 if owner_type == "float4" || target_type == "float4"
          return :float8 if owner_type == "float8" || target_type == "float8"

          return :numeric
        end
        other = if TEXT_TYPES.include?(owner_type)
          target_type
        elsif TEXT_TYPES.include?(target_type)
          owner_type
        end
        return :uuid if other == "uuid"
        return :text_date if other == "date"
        return :text_number if NUMERIC_TYPES.include?(other)

        if owner_type == "citext" || target_type == "citext"
          folding = CitextKeys.new(reflection.target_class.adapter)
          folding.prepare(keys, &:itself)
          return folding
        end
        return :bpchar if owner_type == "bpchar" || target_type == "bpchar"

        nil
      end

      def target_batch(base_relation, reflection, target_key, batch, equivalence)
        case equivalence
        when :array
          # ArrayHandler treats the whole batch as one multidimensional array.
          predicates = batch.map { |key| base_relation.where(target_key => key).where_clause.ast }
          return base_relation.where(Arel::Nodes::Or.new(predicates))
        when :numeric, :float4, :float8
          # Compare in a common type because integer codecs reject fractional keys.
          column = Arel::Table.new(reflection.table_name)[target_key]
          column = Arel::Nodes::NamedFunction.new("float4", [column]) if equivalence == :float4
          binds = batch.map { |key| Arel::Nodes::BoundSqlLiteral.new("?::#{equivalence}", [key.to_s], nil) }
          return base_relation.where(column.in(binds))
        when :uuid, :text_date, :text_number
          return text_batch(base_relation, reflection, target_key, batch, equivalence)
        end

        return base_relation.where(target_key => batch) unless batch.any? { |key| ValueEquality.nan?(key) }

        # The decimal codec reads PostgreSQL NaN but rejects it as a numeric input.
        column = Arel::Table.new(reflection.table_name)[target_key]
        matches_nan = base_relation.where(column.eq(Arel::Nodes::BindParam.new("NaN")))
        other_keys = batch.reject { |key| ValueEquality.nan?(key) }
        other_keys.empty? ? matches_nan : matches_nan.or(base_relation.where(target_key => other_keys))
      end

      def text_batch(base_relation, reflection, target_key, batch, equivalence)
        target_type = safe_column_type(reflection.target_class, target_key, table_name: reflection.table_name)
        unless TEXT_TYPES.include?(target_type)
          return base_relation.where(target_key => batch.map(&:rstrip))
        end

        if equivalence == :uuid
          column = Arel::Table.new(reflection.table_name)[target_key]
          return base_relation.where(column.lower.in(batch.map { |key| Arel::Nodes::BindParam.new(key) }))
        end

        strings = batch.map { |key| key.is_a?(BigDecimal) ? key.to_s("F").delete_suffix(".0") : key.to_s }
        base_relation.where(target_key => strings)
      end

      def safe_column_type(model, column_name, table_name: nil)
        return nil if model.respond_to?(:adapter) && model.adapter.nil?

        if table_name && model.respond_to?(:table_name) && table_name != model.table_name.to_s
          return nil unless model.respond_to?(:schema_cache) && model.schema_cache

          return model.schema_cache.fetch(table_name)&.column(column_name)&.type_name
        end

        return nil unless model.respond_to?(:table_metadata)

        model.table_metadata&.column(column_name)&.type_name
      rescue Schema::SchemaError, ConfigurationError
        nil
      end

      def normalize_join_key(key, equivalence)
        return NAN_KEY_SENTINEL if ValueEquality.nan?(key)
        return if key.nil?
        case equivalence
        when :float4 then [key.to_f].pack("f").unpack1("f")
        when :float8 then key.to_f
        when :numeric, :text_number then BigDecimal(key.to_s, exception: false) || key
        when :uuid then key.rstrip.downcase
        when :text_date then key.to_s.rstrip
        when CitextKeys then equivalence.fold(key)
        when :bpchar then key.is_a?(String) ? key.sub(/ +\z/, "") : key
        else key
        end
      end

      def queryable_target_class(reflection)
        # The target model supplies its own query executor and adapter.
        target_class = reflection.target_class
        unless target_class.respond_to?(:where)
          raise ConfigurationError, "configure ValueRecord::Querying on #{target_class} to preload #{reflection.name}"
        end

        target_class
      end

      def alternate_table?(reflection, target_class)
        target_class.respond_to?(:table_name) && reflection.table_name != target_class.table_name.to_s
      end

      def target_relation(reflection, target_class)
        return target_class unless alternate_table?(reflection, target_class)

        table = Arel::Table.new(reflection.table_name).freeze
        executor = target_class.respond_to?(:query_executor) ? target_class.query_executor : nil
        predicate_builder = build_override_predicate_builder(target_class, table, reflection.table_name)
        # An expression forces projection mapping even when the two tables have identical columns.
        Relation.new(target_class, table:, executor:, predicate_builder:).select(SqlExpression.new("*"))
      end

      def build_override_predicate_builder(target_class, table, table_name)
        return nil unless target_class.respond_to?(:schema_cache) && target_class.schema_cache

        pk_override = target_class.respond_to?(:schema_primary_key_override, true) ? target_class.send(:schema_primary_key_override) : nil
        metadata = target_class.schema_cache.fetch(table_name, primary_key: pk_override)
        registry = target_class.respond_to?(:type_registry) ? target_class.type_registry : Types.default_registry
        attribute_types = target_class.respond_to?(:explicit_attribute_types) ? target_class.explicit_attribute_types : nil
        Relation::PredicateBuilder.new(table, metadata, type_registry: registry, attribute_types:)
      end

      def target_primary_key(reflection, target_class)
        pk = target_class.respond_to?(:primary_key) ? target_class.primary_key : nil
        return nil if pk.nil? || pk == false

        if target_class.respond_to?(:schema_cache) && !target_class.schema_cache.nil?
          if alternate_table?(reflection, target_class)
            pk_override = target_class.respond_to?(:schema_primary_key_override, true) ? target_class.send(:schema_primary_key_override) : nil
            return target_class.schema_cache.fetch(reflection.table_name, primary_key: pk_override).primary_key
          end
          return target_class.table_metadata.primary_key if target_class.respond_to?(:table_metadata)
        end

        pk
      end
    end
  end
end
