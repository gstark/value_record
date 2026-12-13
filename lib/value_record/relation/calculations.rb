# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/relation/executor"
require "value_record/schema/errors"
require "value_record/types"
require "value_record/types/integer_codec"
require "value_record/value_freezer"

module ValueRecord
  class Relation
    module Calculations
      NUMERIC_OID = 1700
      EMPTY_GROUPED_RESULT = {}.freeze
      CALCULATION_ALIAS = "__vr_calc"
      SUBQUERY_COLUMN_ALIAS = "__vr_calc_col"
      INTEGER_PATTERN = /\A[+-]?\d+\z/
      STAR = Arel.star.freeze
      AGGREGATE_FUNCTION_NAMES = %w[
        any_value array_agg avg bit_and bit_or bit_xor bool_and bool_or count every
        json_agg json_object_agg jsonb_agg jsonb_object_agg max min mode
        percentile_cont percentile_disc range_agg range_intersect_agg
        regr_avgx regr_avgy regr_count regr_intercept regr_r2 regr_slope regr_sxx regr_sxy regr_syy
        stddev stddev_pop stddev_samp string_agg sum var_pop var_samp variance xmlagg
      ].to_h { |name| [name, true] }.freeze
      AGGREGATE_SQL_PATTERN = /\b(?:#{AGGREGATE_FUNCTION_NAMES.keys.join("|")})\s*\(/i
      private_constant :NUMERIC_OID, :EMPTY_GROUPED_RESULT, :CALCULATION_ALIAS, :SUBQUERY_COLUMN_ALIAS,
        :INTEGER_PATTERN, :STAR, :AGGREGATE_FUNCTION_NAMES, :AGGREGATE_SQL_PATTERN

      def count(column_name = UNSPECIFIED, &block)
        if block
          unless column_name.equal?(UNSPECIFIED)
            raise ArgumentError, "count cannot accept both a column argument and a block"
          end
          return 0 if null_relation? || limit_value == 0

          return to_a.count(&block)
        end

        normalized = column_name.equal?(UNSPECIFIED) ? nil : column_name
        calculate(:count, normalized)
      end

      def sum(column_name = nil)
        calculate(:sum, column_name)
      end

      def minimum(column_name)
        calculate(:minimum, column_name)
      end

      def maximum(column_name)
        calculate(:maximum, column_name)
      end

      def average(column_name)
        calculate(:average, column_name)
      end

      # With no arguments, pluck reads table.* and returns scalars for a one-column table.
      def pluck(*column_names)
        columns = column_names.map { |name| build_select_node(name) }
        return EMPTY_RESULT if null_relation? || limit_value == 0

        executor = resolve_calculation_executor!
        compiled = with_state(@state.with(select_values: columns)).compiled_query
        result = execute_calculation_query(executor, compiled, preparable: compiled.preparable?)
        return EMPTY_RESULT if result.empty?

        decode_plucked_rows(executor, result, columns)
      end

      def pick(column_name, *other_columns)
        limit(capped_limit(1)).pluck(column_name, *other_columns).first
      end

      def ids
        raise_missing_primary_key! if explicitly_keyless_model?
        return EMPTY_RESULT if null_relation? || limit_value == 0

        pluck(resolve_primary_key!)
      end

      private

      def decode_plucked_rows(executor, result, columns)
        decoders = result.column_types.map.with_index do |column, index|
          node = columns.empty? ? @table[column.name] : unwrap_alias_node(columns[index])
          build_node_decoder(executor, node, column.oid, fallback_name: column.name.to_sym)
        end

        if decoders.size == 1
          decoder = decoders.first
          return result.rows.map { |row| decoder.call(row.first) }.freeze
        end

        result.rows.map do |row|
          Array.new(decoders.size) { |index| decoders[index].call(row[index]) }.freeze
        end.freeze
      end

      def model_attribute_field(node)
        return nil unless node.is_a?(Arel::Attributes::Attribute)
        return nil unless @model.respond_to?(:explicit_attribute_types)
        same_table = node.relation == @table || (node.relation.respond_to?(:name) && node.relation.name.to_s == @table.name)
        return nil unless same_table

        node.name.to_sym
      end

      def calculate(operation, column_name)
        target = resolve_calculation_target(operation, column_name)

        if null_relation? || limit_value == 0
          return group_values.empty? ? empty_calculation_value(operation) : EMPTY_GROUPED_RESULT
        end

        executor = resolve_calculation_executor!
        if group_values.empty?
          execute_ungrouped_calculation(executor, operation, target)
        else
          execute_grouped_calculation(executor, operation, target)
        end
      end

      def resolve_calculation_target(operation, column_name)
        if operation == :count
          return nil if column_name.nil?
          return :all if column_name == :all
        elsif column_name.nil?
          raise ArgumentError, "#{operation} requires a column argument"
        end

        case column_name
        when Arel::Nodes::SqlLiteral
          raise ArgumentError, "raw Arel::Nodes::SqlLiteral is not supported in #{operation}; use ValueRecord::SqlExpression instead"
        when Symbol, String
          name = validate_identifier_for(column_name, clause: operation.to_s, role: "column")
          @table[-name].freeze
        when Arel::Attributes::Attribute
          validate_expression_attribute(column_name, clause: operation.to_s, allow_star: false)
          freeze_node(column_name)
        when Arel::Nodes::BoundSqlLiteral
          freeze_node(column_name)
        when Arel::Nodes::Function
          validate_expression_function(column_name, clause: operation.to_s, allow_star: false)
          freeze_node(column_name)
        else
          raise ArgumentError, "unsupported #{operation} argument: #{column_name.inspect}"
        end
      end

      def resolve_calculation_executor!
        if @executor.nil?
          raise ConfigurationError, "no query executor configured for #{model_label}"
        end
        unless @executor.respond_to?(:adapter) && @executor.respond_to?(:type_registry)
          raise ConfigurationError, "calculations require a ValueRecord::Relation::Executor for #{model_label}"
        end

        @executor
      end

      def empty_calculation_value(operation)
        (operation == :count || operation == :sum) ? 0 : nil
      end

      def execute_ungrouped_calculation(executor, operation, target)
        manager = if operation == :count
          build_ungrouped_count_manager(target)
        else
          build_ungrouped_aggregate_manager(operation, target)
        end

        compiled = compile_calculation_manager(executor, manager)
        result = execute_calculation_query(executor, compiled)
        return empty_calculation_value(operation) if result.empty?

        decoder = build_calculation_decoder(executor, operation, target, result.column_types.first.oid)
        decoder.call(result.rows.first.first)
      end

      def execute_grouped_calculation(executor, operation, target)
        unique_groups = group_values.uniq
        aggregate = if operation == :count
          _mode, expr, distinct = resolve_count_mode(target, grouped: true)
          Arel::Nodes::Count.new([expr], distinct)
        else
          build_aggregate_node(operation, target, distinct_value == true)
        end

        manager = Executor.build_select_manager(except(:select, :distinct, :group))
        group_projections = unique_groups.each_with_index.map do |node, index|
          alias_calculation_projection(node, "__vr_group_#{index}")
        end
        group_clauses = unique_groups.each_with_index.map do |node, index|
          expression_contains_binds?(node) ? Arel::Nodes::SqlLiteral.new((index + 1).to_s) : node
        end
        manager.projections = group_projections + [alias_calculation_projection(aggregate, CALCULATION_ALIAS)]
        manager.group(*group_clauses)

        compiled = compile_calculation_manager(executor, manager)
        result = execute_calculation_query(executor, compiled)
        return EMPTY_GROUPED_RESULT if result.empty?

        group_count = unique_groups.size
        calc_oid = result.column_types[group_count].oid
        group_decoders = unique_groups.each_with_index.map do |node, index|
          build_node_decoder(executor, node, result.column_types[index].oid)
        end
        calc_decoder = build_calculation_decoder(executor, operation, target, calc_oid)

        mapped = {}
        result.rows.each do |row|
          key = if group_count == 1
            group_decoders.first.call(row.first)
          else
            Array.new(group_count) { |index| group_decoders[index].call(row[index]) }.freeze
          end
          mapped[key] = calc_decoder.call(row[group_count])
        end
        mapped.freeze
      end

      def build_ungrouped_count_manager(target)
        mode, expr, distinct = resolve_count_mode(target, grouped: false)

        if mode == :distinct_rows_subquery || mode == :selected_rows_subquery || mode == :aggregate_rows_subquery
          keep_inner_having = mode == :aggregate_rows_subquery || select_values.any? { |node| aggregate_expression?(node) }
          inner_scope = if keep_inner_having
            (limit_value || offset_value) ? self : except(:order)
          elsif limit_value || offset_value
            except(:having)
          else
            except(:order, :having)
          end
          inner_manager = Executor.build_select_manager(inner_scope)
          wildcard_only = select_values.empty? || (select_values.one? && star_attribute?(unwrap_alias_node(select_values.first)))
          unless wildcard_only
            inner_manager.projections = select_values.each_with_index.map do |node, index|
              unwrapped = unwrap_alias_node(node)
              if star_attribute?(unwrapped)
                unwrapped
              else
                alias_calculation_projection(strip_sql_alias(unwrapped), "__vr_col_#{index}")
              end
            end
          end
          wrap_count_subquery(inner_manager, Arel::Nodes::Count.new([STAR], false), include_having: !keep_inner_having)
        elsif limit_value || offset_value
          if mode == :rows
            inner_manager = Executor.build_select_manager(except(:select, :distinct, :having))
            inner_manager.projections = [Arel.sql("1 AS one")]
            wrap_count_subquery(inner_manager, Arel::Nodes::Count.new([STAR], false))
          else
            extra_orders = distinct ? extra_distinct_order_expressions(expr) : []
            inner_scope = distinct ? except(:select, :having) : except(:select, :distinct, :having)
            inner_manager = Executor.build_select_manager(inner_scope)
            inner_projections = [alias_calculation_projection(expr, SUBQUERY_COLUMN_ALIAS)]
            extra_orders.each_with_index do |order_expr, index|
              inner_projections << alias_calculation_projection(order_expr, "__vr_order_#{index}")
            end
            inner_manager.projections = inner_projections
            subquery = inner_manager.as("subquery_for_count")
            outer = Arel::SelectManager.new(subquery)
            outer_distinct = distinct && !extra_orders.empty?
            outer.project(alias_calculation_projection(Arel::Nodes::Count.new([subquery[SUBQUERY_COLUMN_ALIAS]], outer_distinct), CALCULATION_ALIAS))
            outer.having(having_clause.ast) unless having_clause.empty?
            outer
          end
        else
          manager = Executor.build_select_manager(except(:order, :select, :distinct))
          manager.projections = [alias_calculation_projection(Arel::Nodes::Count.new([expr], distinct), CALCULATION_ALIAS)]
          manager
        end
      end

      def wrap_count_subquery(inner_manager, aggregate, include_having: true)
        subquery = inner_manager.as("subquery_for_count")
        outer = Arel::SelectManager.new(subquery)
        outer.project(alias_calculation_projection(aggregate, CALCULATION_ALIAS))
        outer.having(having_clause.ast) if include_having && !having_clause.empty?
        outer
      end

      def build_ungrouped_aggregate_manager(operation, target)
        distinct = distinct_value == true

        if limit_value || offset_value
          inner_manager = Executor.build_select_manager(distinct ? except(:select, :having) : except(:select, :distinct, :having))
          has_having = !having_clause.empty?
          project_star = has_having && !distinct && joins_values.empty? && target.is_a?(Arel::Attributes::Attribute)
          subquery_col = (has_having && target.is_a?(Arel::Attributes::Attribute)) ? target.name.to_s : SUBQUERY_COLUMN_ALIAS
          inner_projections = project_star ? [@table[STAR]] : [alias_calculation_projection(target, subquery_col)]
          extra_orders = (distinct && !project_star) ? extra_distinct_order_expressions(target) : []
          extra_orders.each_with_index do |expr, index|
            inner_projections << alias_calculation_projection(expr, "__vr_order_#{index}")
          end
          inner_manager.projections = inner_projections
          subquery = inner_manager.as("subquery_for_#{operation}")
          outer = Arel::SelectManager.new(subquery)
          outer_distinct = distinct && !extra_orders.empty?
          aggregate = build_aggregate_node(operation, subquery[subquery_col], outer_distinct)
          outer.project(alias_calculation_projection(aggregate, CALCULATION_ALIAS))
          outer.having(having_clause.ast) unless having_clause.empty?
          outer
        else
          manager = Executor.build_select_manager(except(:order, :select, :distinct))
          aggregate = build_aggregate_node(operation, target, distinct)
          manager.projections = [alias_calculation_projection(aggregate, CALCULATION_ALIAS)]
          manager
        end
      end

      def resolve_count_mode(target, grouped:)
        distinct = distinct_value == true

        unless target.nil? || target == :all
          return [:column, strip_sql_alias(target), distinct]
        end

        if target == :all && !(grouped && distinct && select_values.size > 1)
          return resolve_wildcard_count_mode(distinct: distinct, grouped: grouped, preserve_selected_distinct: !select_values.empty?)
        end

        if select_values.empty? || (select_values.one? && star_attribute?(unwrap_alias_node(select_values.first)))
          resolve_wildcard_count_mode(distinct: distinct, grouped: grouped, preserve_selected_distinct: false)
        elsif select_values.one?
          selected = strip_sql_alias(unwrap_alias_node(select_values.first))
          if aggregate_expression?(selected)
            return grouped ? resolve_wildcard_count_mode(distinct: distinct, grouped: true, preserve_selected_distinct: false) : [:aggregate_rows_subquery, nil, distinct]
          end

          [:column, selected, distinct]
        elsif !grouped
          [:selected_rows_subquery, nil, distinct]
        elsif !distinct
          [:rows, STAR, false]
        else
          expressions = select_values.map { |node| strip_sql_alias(unwrap_alias_node(node)) }.freeze
          [:column, Arel::Nodes::NamedFunction.new("ROW", expressions).freeze, true]
        end
      end

      def resolve_wildcard_count_mode(distinct:, grouped:, preserve_selected_distinct:)
        return [:rows, STAR, false] unless distinct

        unless grouped
          if limit_value || offset_value || preserve_selected_distinct
            return [:distinct_rows_subquery, nil, true]
          end

          pk = unique_non_null_primary_key
          return [:column, @table[pk].freeze, true] if pk
          return [:distinct_rows_subquery, nil, true]
        end

        pk = resolve_primary_key
        return [:column, @table[pk].freeze, true] if pk

        raise_missing_primary_key!
      end

      def unique_non_null_primary_key
        return nil if explicitly_keyless_model?

        metadata = resolve_table_metadata
        return nil unless metadata && !metadata.view?

        pk = metadata.primary_key
        return nil unless pk

        pk_col = metadata.column(pk)
        return nil unless pk_col && !pk_col.nullable && pk_col.unique == true

        pk
      end

      def build_aggregate_node(operation, expression, distinct)
        node = case operation
        when :count then Arel::Nodes::Count.new([expression], distinct)
        when :sum then Arel::Nodes::Sum.new([expression])
        when :minimum then Arel::Nodes::Min.new([expression])
        when :maximum then Arel::Nodes::Max.new([expression])
        when :average then Arel::Nodes::Avg.new([expression])
        else
          raise ArgumentError, "unsupported calculation: #{operation.inspect}"
        end
        node.distinct = true if distinct && operation != :count
        node
      end

      def compile_calculation_manager(executor, manager)
        if executor.respond_to?(:compile_manager)
          executor.compile_manager(manager)
        else
          Arel::Compiler.compile(manager, bind_casted_literals: true)
        end
      end

      def execute_calculation_query(executor, compiled, preparable: false)
        adapter = executor.adapter
        use_raw = adapter.is_a?(Adapter) && (
          (@model.respond_to?(:explicit_attribute_types) && !@model.explicit_attribute_types.empty?) ||
          !executor.type_registry.equal?(Types.default_registry)
        )
        if use_raw
          adapter.execute_raw(compiled.sql, compiled.binds, category: :select, preparable:) do |pg_result|
            RowMapper.extract_fallback_result(pg_result)
          end
        elsif adapter.is_a?(Adapter)
          adapter.execute(compiled.sql, compiled.binds, category: :select, preparable:)
        else
          adapter.execute(compiled.sql, compiled.binds, category: :select)
        end
      end

      def build_node_decoder(executor, node, oid, fallback_name: nil)
        field = model_attribute_field(node)
        override = @model.explicit_attribute_types[field] if field
        name = field || field_name_for_node(node, fallback_name)
        if override.respond_to?(:deserialize)
          return ->(raw) { ValueFreezer.freeze_copy(Types.call_codec_method(override, :deserialize, raw, field: name)) }
        end

        codec = codec_for_node(executor, node, oid)
        decoder = build_registry_decoder(codec, name)
        return decoder unless override

        ->(raw) { @model.send(:cast_and_freeze_attribute_value, field, decoder.call(raw)) }
      end

      def build_registry_decoder(codec, name)
        if Types.trusted_builtin_codec?(codec)
          ->(raw) { codec.deserialize(raw, field: name) }
        else
          ->(raw) { ValueFreezer.freeze_copy(Types.call_codec_method(codec, :deserialize, raw, field: name)) }
        end
      end

      def field_name_for_node(node, fallback = nil)
        unwrapped = unwrap_alias_node(node)
        return unwrapped.name.to_sym if unwrapped.is_a?(Arel::Attributes::Attribute)

        fallback
      end

      def build_calculation_decoder(executor, operation, target, oid)
        field = (operation == :count) ? nil : model_attribute_field(target)
        override = @model.explicit_attribute_types[field] if field
        override = nil if override && operation == :average && average_widened_from_column?(executor, target, oid)
        name = field || field_name_for_node(target, operation)
        empty_value = empty_calculation_value(operation)

        if override.respond_to?(:deserialize)
          return lambda do |raw|
            raw.nil? ? empty_value : ValueFreezer.freeze_copy(Types.call_codec_method(override, :deserialize, raw, field: name))
          end
        end

        base_decoder = if operation == :sum && oid == NUMERIC_OID && integer_column_target?(executor, target)
          lambda do |raw|
            next raw if raw.is_a?(Integer)
            next Integer(raw, 10) if raw.is_a?(String) && INTEGER_PATTERN.match?(raw)

            build_registry_decoder(executor.type_registry.resolve!(oid:), name).call(raw)
          end
        else
          codec = codec_for_node(executor, target, oid)
          build_registry_decoder(codec, name)
        end

        if override
          lambda do |raw|
            raw.nil? ? empty_value : @model.send(:cast_and_freeze_attribute_value, field, base_decoder.call(raw))
          end
        else
          lambda do |raw|
            raw.nil? ? empty_value : base_decoder.call(raw)
          end
        end
      end

      def average_widened_from_column?(executor, target, oid)
        column = resolve_attribute_column(executor, target)
        return false unless column && column.oid != oid

        !resolve_registry_oid(executor.type_registry, oid).nil?
      end

      def integer_column_target?(executor, target)
        column = resolve_attribute_column(executor, target)
        return false unless column

        executor.type_registry.for_column(column).is_a?(Types::IntegerCodec)
      rescue Types::UnknownTypeError
        false
      end

      def resolve_registry_oid(registry, oid)
        if registry.respond_to?(:resolve_or_nil)
          registry.resolve_or_nil(oid:)
        else
          registry.resolve!(oid:)
        end
      rescue Types::UnknownTypeError
        nil
      end

      def codec_for_node(executor, node, oid)
        registry = executor.type_registry
        codec = resolve_registry_oid(registry, oid)
        return codec if codec

        column = resolve_attribute_column(executor, node)
        return registry.for_column(column) if column && column.oid == oid

        registry.resolve!(oid:)
      end

      def resolve_attribute_column(executor, node)
        return nil unless node.is_a?(Arel::Attributes::Attribute)
        return nil unless executor.respond_to?(:schema_cache) && executor.schema_cache

        table_name = resolve_attribute_table_name(node)
        return nil unless table_name

        pk_override = (table_name == @table.name && executor.respond_to?(:primary_key)) ? executor.primary_key : nil
        executor.schema_cache.fetch(table_name, primary_key: pk_override).column(node.name)
      rescue Schema::SchemaError
        nil
      end

      def resolve_attribute_table_name(attribute)
        relation = attribute.relation
        return nil unless relation.respond_to?(:name)

        name = relation.name.to_s
        return @table.name if relation == @table || name == @table.name

        join = joins_values.find { |entry| entry.table == relation || entry.table_alias == name || entry.table_name == name }
        join ? join.table_name : name
      end

      def alias_calculation_projection(expression, alias_name)
        alias_node = Arel::Nodes::UnqualifiedColumn.new(@table[-alias_name].freeze).freeze
        Arel::Nodes::As.new(expression, alias_node).freeze
      end

      def unwrap_alias_node(node)
        node.is_a?(Arel::Nodes::As) ? node.left : node
      end

      def extra_distinct_order_expressions(target)
        return [] if order_values.empty?

        order_values.map { |order| unwrap_order_expression(order) }.reject { |expr| expr == target }.uniq
      end

      def unwrap_order_expression(node)
        node.is_a?(Arel::Nodes::Ordering) ? unwrap_order_expression(node.expr) : node
      end

      def strip_sql_alias(node)
        sql = case node
        when Arel::Nodes::BoundSqlLiteral
          node.sql_with_placeholders
        when Arel::Nodes::SqlLiteral
          node.to_s
        else
          return node
        end

        stripped = strip_top_level_sql_alias(sql)
        return node if stripped.equal?(sql)

        case node
        when Arel::Nodes::BoundSqlLiteral
          Arel::Nodes::BoundSqlLiteral.new(stripped, node.positional_binds, node.named_binds)
        else
          Arel.sql(stripped)
        end
      end

      def strip_top_level_sql_alias(sql)
        depth = 0
        last_as_index = nil
        i = 0
        len = sql.length

        while i < len
          ch = sql[i]
          if (ch == "E" || ch == "e") && sql[i + 1] == "'" && (i == 0 || !/[[:alnum:]_$]/.match?(sql[i - 1]))
            i = skip_escape_single_quoted(sql, i + 2, len)
            next
          elsif ch == "'"
            i = skip_single_quoted(sql, i + 1, len)
            next
          elsif ch == '"'
            i = skip_double_quoted(sql, i + 1, len)
            next
          elsif ch == "$" && (tag = match_dollar_tag(sql, i))
            close_idx = sql.index(tag, i + tag.length)
            i = close_idx ? close_idx + tag.length : len
            next
          elsif ch == "-" && sql[i + 1] == "-"
            nl = sql.index("\n", i + 2)
            i = nl ? nl + 1 : len
            next
          elsif ch == "/" && sql[i + 1] == "*"
            i = skip_block_comment(sql, i + 2, len)
            next
          elsif ch == "("
            depth += 1
          elsif ch == ")"
            depth -= 1 if depth > 0
          elsif depth == 0 && (ch == "A" || ch == "a") &&
              (sql[i + 1] == "S" || sql[i + 1] == "s") &&
              i > 0 && alias_boundary_before?(sql, i - 1) &&
              i + 2 < len && alias_boundary_after?(sql, i + 2)
            last_as_index = i
          end
          i += 1
        end

        return sql unless last_as_index

        tail = sql[(last_as_index + 2)..]
        return sql unless valid_alias_tail?(tail)

        sql[0...last_as_index].rstrip
      end

      def skip_escape_single_quoted(sql, i, len)
        while i < len
          ch = sql[i]
          if ch == "\\"
            i += 2
          elsif ch == "'"
            return i + 1 unless sql[i + 1] == "'"
            i += 2
          else
            i += 1
          end
        end
        len
      end

      def skip_single_quoted(sql, i, len)
        while i < len
          if sql[i] == "'"
            return i + 1 unless sql[i + 1] == "'"
            i += 2
          else
            i += 1
          end
        end
        len
      end

      def skip_double_quoted(sql, i, len)
        while i < len
          if sql[i] == '"'
            return i + 1 unless sql[i + 1] == '"'
            i += 2
          else
            i += 1
          end
        end
        len
      end

      def match_dollar_tag(sql, i)
        m = /\G\$(?:[[:alpha:]_][[:alnum:]_]*)?\$/.match(sql, i)
        m ? m[0] : nil
      end

      def skip_block_comment(sql, i, len)
        comment_depth = 1
        while i < len && comment_depth > 0
          if sql[i] == "/" && sql[i + 1] == "*"
            comment_depth += 1
            i += 2
          elsif sql[i] == "*" && sql[i + 1] == "/"
            comment_depth -= 1
            i += 2
          else
            i += 1
          end
        end
        i
      end

      def alias_boundary_before?(sql, idx)
        /\s/.match?(sql[idx]) || (sql[idx] == "/" && idx > 0 && sql[idx - 1] == "*")
      end

      def alias_boundary_after?(sql, idx)
        /\s/.match?(sql[idx]) || (sql[idx] == "/" && sql[idx + 1] == "*")
      end

      def valid_alias_tail?(tail)
        i = skip_ws_and_comments(tail, 0, tail.length)
        return false if i == 0 || i >= tail.length

        if tail[i] == '"'
          i = skip_double_quoted(tail, i + 1, tail.length)
        elsif (m = /\G[[:alpha:]_][[:alnum:]_$]*/.match(tail, i))
          i += m[0].length
        else
          return false
        end

        skip_ws_and_comments(tail, i, tail.length) == tail.length
      end

      def skip_ws_and_comments(sql, i, len)
        while i < len
          if /\s/.match?(sql[i])
            i += 1
          elsif sql[i] == "-" && sql[i + 1] == "-"
            nl = sql.index("\n", i + 2)
            i = nl ? nl + 1 : len
          elsif sql[i] == "/" && sql[i + 1] == "*"
            i = skip_block_comment(sql, i + 2, len)
          else
            break
          end
        end
        i
      end

      def aggregate_expression?(node)
        case node
        when Arel::Nodes::Count, Arel::Nodes::Sum, Arel::Nodes::Max, Arel::Nodes::Min, Arel::Nodes::Avg
          true
        when Arel::Nodes::NamedFunction
          return true if node.distinct
          return true if AGGREGATE_FUNCTION_NAMES.key?(node.name.to_s.downcase)

          Array(node.expressions).any? { |expr| aggregate_expression?(expr) }
        when Arel::Nodes::Function
          Array(node.expressions).any? { |expr| aggregate_expression?(expr) }
        when Arel::Nodes::As
          aggregate_expression?(node.left)
        when Arel::Nodes::Unary
          aggregate_expression?(node.expr)
        when Arel::Nodes::Binary
          aggregate_expression?(node.left) || aggregate_expression?(node.right)
        when Arel::Nodes::Nary
          node.children.any? { |child| aggregate_expression?(child) }
        when Arel::Nodes::BoundSqlLiteral
          sql_contains_aggregate?(node.sql_with_placeholders)
        when Arel::Nodes::SqlLiteral
          sql_contains_aggregate?(node.to_s)
        else
          false
        end
      end

      def sql_contains_aggregate?(sql)
        unquoted = +""
        i = 0
        len = sql.length
        while i < len
          ch = sql[i]
          if (ch == "E" || ch == "e") && sql[i + 1] == "'" && (i == 0 || !/[[:alnum:]_$]/.match?(sql[i - 1]))
            unquoted << " "
            i = skip_escape_single_quoted(sql, i + 2, len)
          elsif ch == "'"
            unquoted << " "
            i = skip_single_quoted(sql, i + 1, len)
          elsif ch == '"'
            unquoted << " "
            i = skip_double_quoted(sql, i + 1, len)
          elsif ch == "$" && (tag = match_dollar_tag(sql, i))
            unquoted << " "
            close_idx = sql.index(tag, i + tag.length)
            i = close_idx ? close_idx + tag.length : len
          elsif ch == "-" && sql[i + 1] == "-"
            unquoted << " "
            nl = sql.index("\n", i + 2)
            i = nl ? nl + 1 : len
          elsif ch == "/" && sql[i + 1] == "*"
            unquoted << " "
            i = skip_block_comment(sql, i + 2, len)
          else
            unquoted << ch
            i += 1
          end
        end
        AGGREGATE_SQL_PATTERN.match?(unquoted)
      end

      def star_attribute?(node)
        node.is_a?(Arel::Attributes::Attribute) && node.name.to_s == "*"
      end

      def expression_contains_binds?(node)
        case node
        when Arel::Nodes::BindParam, Arel::Nodes::Casted, Arel::Nodes::Quoted
          true
        when Arel::Nodes::BoundSqlLiteral
          !node.positional_binds.empty? || !node.named_binds.empty?
        when Arel::Nodes::Function
          Array(node.expressions).any? { |expr| expression_contains_binds?(expr) }
        when Arel::Nodes::Matches
          expression_contains_binds?(node.left) ||
            expression_contains_binds?(node.right) ||
            (!node.escape.nil? && expression_contains_binds?(node.escape))
        when Arel::Nodes::Binary
          expression_contains_binds?(node.left) || expression_contains_binds?(node.right)
        when Arel::Nodes::Unary
          expression_contains_binds?(node.expr)
        when Arel::Nodes::Nary
          node.children.any? { |child| expression_contains_binds?(child) }
        when Array
          node.any? { |item| expression_contains_binds?(item) }
        when Arel::Attributes::Attribute, Arel::Table, Arel::Nodes::SqlLiteral,
             Arel::Nodes::True, Arel::Nodes::False, Arel::Nodes::Distinct
          false
        when Arel::Nodes::Node
          node.instance_variables.any? { |ivar| expression_contains_binds?(node.instance_variable_get(ivar)) }
        else
          false
        end
      end
    end
  end
end
