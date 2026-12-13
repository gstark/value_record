# frozen_string_literal: true

require "value_record/arel"
require "value_record/errors"
require "value_record/relation/executor"
require "value_record/schema/errors"
require "value_record/types/integer_codec"

module ValueRecord
  class Relation
    module Calculations
      NUMERIC_OID = 1700
      EMPTY_GROUPED_RESULT = {}.freeze
      CALCULATION_ALIAS = "__vr_calc"
      SUBQUERY_COLUMN_ALIAS = "__vr_calc_col"
      INTEGER_PATTERN = /\A[+-]?\d+\z/
      STAR = Arel.star.freeze
      private_constant :NUMERIC_OID, :EMPTY_GROUPED_RESULT, :CALCULATION_ALIAS, :SUBQUERY_COLUMN_ALIAS, :INTEGER_PATTERN, :STAR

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
        adapter = executor.adapter
        result = if adapter.is_a?(Adapter) && @model.respond_to?(:explicit_attribute_types) && !@model.explicit_attribute_types.empty?
          adapter.execute_raw(compiled.sql, compiled.binds, category: :select, preparable: compiled.preparable?) do |pg_result|
            RowMapper.extract_fallback_result(pg_result)
          end
        elsif adapter.is_a?(Adapter)
          adapter.execute(compiled.sql, compiled.binds, category: :select, preparable: compiled.preparable?)
        else
          adapter.execute(compiled.sql, compiled.binds, category: :select)
        end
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
          field = model_attribute_field(node)
          override = @model.explicit_attribute_types[field] if field
          name = field || column.name.to_sym
          if override.respond_to?(:deserialize)
            next ->(raw) { ValueFreezer.freeze_copy(Types.call_codec_method(override, :deserialize, raw, field: name)) }
          end

          codec = codec_for_node(executor, node, column.oid)
          decoder = if Types.trusted_builtin_codec?(codec)
            ->(raw) { codec.deserialize(raw, field: name) }
          else
            ->(raw) { ValueFreezer.freeze_copy(Types.call_codec_method(codec, :deserialize, raw, field: name)) }
          end
          next decoder unless override

          ->(raw) { @model.send(:cast_and_freeze_attribute_value, field, decoder.call(raw)) }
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
        result = executor.adapter.execute(compiled.sql, compiled.binds, category: :select)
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
          bound_sql_with_binds?(node) ? Arel::Nodes::SqlLiteral.new((index + 1).to_s) : node
        end
        manager.projections = group_projections + [alias_calculation_projection(aggregate, CALCULATION_ALIAS)]
        manager.group(*group_clauses)

        compiled = compile_calculation_manager(executor, manager)
        result = executor.adapter.execute(compiled.sql, compiled.binds, category: :select)
        return EMPTY_GROUPED_RESULT if result.empty?

        group_count = unique_groups.size
        calc_oid = result.column_types[group_count].oid
        group_codecs = unique_groups.each_with_index.map do |node, index|
          codec_for_node(executor, node, result.column_types[index].oid)
        end
        calc_decoder = build_calculation_decoder(executor, operation, target, calc_oid)

        mapped = {}
        result.rows.each do |row|
          key = if group_count == 1
            group_codecs.first.deserialize(row.first)
          else
            Array.new(group_count) { |index| group_codecs[index].deserialize(row[index]) }.freeze
          end
          mapped[key] = calc_decoder.call(row[group_count])
        end
        mapped.freeze
      end

      def build_ungrouped_count_manager(target)
        mode, expr, distinct = resolve_count_mode(target, grouped: false)

        if mode == :distinct_rows_subquery || mode == :selected_rows_subquery
          inner_scope = (limit_value || offset_value) ? except(:having) : except(:order, :having)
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
          wrap_count_subquery(inner_manager, Arel::Nodes::Count.new([STAR], false))
        elsif limit_value || offset_value
          inner_manager = Executor.build_select_manager(except(:select, :distinct, :having))
          if mode == :rows
            inner_manager.projections = [Arel.sql("1 AS one")]
            wrap_count_subquery(inner_manager, Arel::Nodes::Count.new([STAR], false))
          else
            inner_manager.projections = [alias_calculation_projection(expr, SUBQUERY_COLUMN_ALIAS)]
            subquery = inner_manager.as("subquery_for_count")
            outer = Arel::SelectManager.new(subquery)
            outer.project(alias_calculation_projection(Arel::Nodes::Count.new([subquery[SUBQUERY_COLUMN_ALIAS]], distinct), CALCULATION_ALIAS))
            outer.having(having_clause.ast) unless having_clause.empty?
            outer
          end
        else
          manager = Executor.build_select_manager(except(:order, :select, :distinct))
          manager.projections = [alias_calculation_projection(Arel::Nodes::Count.new([expr], distinct), CALCULATION_ALIAS)]
          manager
        end
      end

      def wrap_count_subquery(inner_manager, aggregate)
        subquery = inner_manager.as("subquery_for_count")
        outer = Arel::SelectManager.new(subquery)
        outer.project(alias_calculation_projection(aggregate, CALCULATION_ALIAS))
        outer.having(having_clause.ast) unless having_clause.empty?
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
          if distinct && !order_values.empty? && !project_star
            extra_orders = order_values.map { |order| unwrap_order_expression(order) }.reject { |expr| expr == target }.uniq
            extra_orders.each_with_index do |expr, index|
              inner_projections << alias_calculation_projection(expr, "__vr_order_#{index}")
            end
          end
          inner_manager.projections = inner_projections
          subquery = inner_manager.as("subquery_for_#{operation}")
          outer = Arel::SelectManager.new(subquery)
          aggregate = build_aggregate_node(operation, subquery[subquery_col], false)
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
          [:column, strip_sql_alias(unwrap_alias_node(select_values.first)), distinct]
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

        if !grouped && (limit_value || offset_value || preserve_selected_distinct)
          return [:distinct_rows_subquery, nil, true]
        end

        pk = resolve_primary_key
        return [:column, @table[pk].freeze, true] if pk
        return [:distinct_rows_subquery, nil, true] unless grouped

        raise_missing_primary_key!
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

      def build_calculation_decoder(executor, operation, target, oid)
        if operation == :sum && oid == NUMERIC_OID && integer_column_target?(executor, target)
          return lambda do |raw|
            next 0 if raw.nil?
            next raw if raw.is_a?(Integer)
            next Integer(raw, 10) if raw.is_a?(String) && INTEGER_PATTERN.match?(raw)

            executor.type_registry.resolve!(oid:).deserialize(raw)
          end
        end

        codec = codec_for_node(executor, target, oid)
        empty_value = empty_calculation_value(operation)
        lambda do |raw|
          raw.nil? ? empty_value : codec.deserialize(raw)
        end
      end

      def integer_column_target?(executor, target)
        column = resolve_attribute_column(executor, target)
        return false unless column

        executor.type_registry.for_column(column).is_a?(Types::IntegerCodec)
      rescue Types::UnknownTypeError
        false
      end

      def codec_for_node(executor, node, oid)
        registry = executor.type_registry
        codec = registry.resolve_or_nil(oid:)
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

      def unwrap_order_expression(node)
        case node
        when Arel::Nodes::Ordering
          node.expr
        when Arel::Nodes::NullsFirst, Arel::Nodes::NullsLast
          unwrap_order_expression(node.expr)
        else
          node
        end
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

      def star_attribute?(node)
        node.is_a?(Arel::Attributes::Attribute) && node.name.to_s == "*"
      end

      def bound_sql_with_binds?(node)
        node.is_a?(Arel::Nodes::BoundSqlLiteral) && (!node.positional_binds.empty? || !node.named_binds.empty?)
      end
    end
  end
end
