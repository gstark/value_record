# frozen_string_literal: true

require "value_record/arel/write_compiler"

module ValueRecord
  class Relation
    module BulkMutations
      # Without a WHERE predicate, both methods require allow_unfiltered: true.
      # A positional Hash contains only assignments, including any column
      # named allow_unfiltered. Only the keyword option permits a full-table write.
      #
      # Bulk writes have no snapshot to check. update_all neither increments the
      # version nor touches timestamps automatically. With optimistic locking
      # enabled, the configured locking column cannot be assigned explicitly.
      def update_all(attributes = UNSPECIFIED, allow_unfiltered: false, **kwargs)
        where = bulk_predicate(allow_unfiltered)
        attributes = normalize_bulk_assignments(attributes, kwargs)
        assignments = bind_bulk_assignments(attributes)
        return 0 if null_relation?

        compiled = Arel::WriteCompiler.compile_update(table:, assignments:, where:)
        execute_bulk_write(compiled, :update)
      end

      def delete_all(allow_unfiltered: false)
        where = bulk_predicate(allow_unfiltered)
        return 0 if null_relation?

        compiled = Arel::WriteCompiler.compile_delete(table:, where:)
        execute_bulk_write(compiled, :delete)
      end

      private

      def bulk_schema_cached?
        @executor.is_a?(Executor) && @executor.schema_cache.respond_to?(:cached?) &&
          @executor.schema_cache.cached?(table.name, primary_key: @executor.primary_key)
      end

      def bind_bulk_assignments(attributes)
        # Validate against cached columns on none without issuing a schema query.
        return if null_relation? && !bulk_schema_cached?

        metadata = @executor.schema_cache.fetch(table.name, primary_key: @executor.primary_key)
        attributes.to_h do |name, value|
          column = metadata.column(name)
          raise ArgumentError, "Unknown column #{name.inspect} on #{table.name}" unless column
          raise ArgumentError, "Cannot update generated column #{name.inspect}" if column.generated?
          if column.identity == :always
            raise ArgumentError, "Cannot update GENERATED ALWAYS AS IDENTITY column #{name.inspect}"
          end

          codec = Types.codec_for_model_column(model, column, @executor.type_registry)
          cast, bind_type = Types.prepare_bind(codec, value, field: name)
          [name, Arel::BindValue.new(name: name.to_s, value: cast, type: bind_type)]
        end
      end

      def normalize_bulk_assignments(attributes, kwargs)
        if attributes.equal?(UNSPECIFIED)
          attributes = kwargs
        elsif !kwargs.empty?
          raise ArgumentError, "Cannot pass both positional attributes and keyword arguments"
        end
        raise ArgumentError, "Expected a Hash of assignments" unless attributes.is_a?(Hash)
        raise ArgumentError, "update_all requires at least one assignment" if attributes.empty?

        normalized = {}
        attributes.each do |key, value|
          name = validate_column_name(key).to_sym
          raise ArgumentError, "Duplicate assignment for #{name.inspect}" if normalized.key?(name)

          normalized[name] = value
        end
        locking_column = model.locking_column if model.respond_to?(:locking_column)
        if locking_column && normalized.key?(locking_column)
          raise ArgumentError, "Cannot change locking column #{locking_column.inspect} on #{model_label}"
        end
        normalized
      end

      def execute_bulk_write(compiled, category)
        @executor.adapter.execute(compiled.sql, compiled.binds, category:).affected_rows
      rescue ConstraintViolation => error
        # The driver exception can contain the failing row and bind values.
        safe = error.class.new(error.message, sqlstate: error.sqlstate, constraint_name: error.constraint_name)
        raise safe, cause: nil
      end

      def bulk_predicate(allow_unfiltered)
        unsupported = []
        unsupported << :joins unless joins_values.empty?
        unsupported << :limit unless limit_value.nil?
        unsupported << :offset unless offset_value.nil?
        unsupported << :order unless order_values.empty?
        unsupported << :distinct if distinct_value == true
        unsupported << :select unless select_values.empty?
        unsupported << :group if respond_to?(:group_values) && !group_values.empty?
        unsupported << :having if respond_to?(:having_clause) && !having_clause.empty?
        unless unsupported.empty?
          raise ArgumentError, "Bulk writes do not support #{unsupported.join(", ")}"
        end
        return if null_relation?

        predicate = where_clause.ast unless where_clause.empty?
        if (!predicate || tautology_predicate?(predicate)) && !allow_unfiltered.equal?(true)
          raise ArgumentError, "Unfiltered bulk writes require allow_unfiltered: true"
        end
        unless @executor.is_a?(Executor)
          raise ConfigurationError, "Bulk writes require a query executor with an adapter for #{model_label}"
        end
        predicate
      end

      def tautology_predicate?(node)
        case node
        when Arel::Nodes::True
          true
        when Arel::Nodes::Grouping
          tautology_predicate?(node.expr)
        when Arel::Nodes::Not
          contradiction_predicate?(node.expr)
        when Arel::Nodes::IsNotDistinctFrom
          node.left == node.right
        when Arel::Nodes::NotIn
          empty_or_contradictory_in_rhs?(node.right)
        when Arel::Nodes::NotEqual
          bulk_unboundable?(node.right)
        when Arel::Nodes::GreaterThan, Arel::Nodes::GreaterThanOrEqual
          bulk_unboundable?(node.right) == -1
        when Arel::Nodes::LessThan, Arel::Nodes::LessThanOrEqual
          bulk_unboundable?(node.right) == 1
        when Arel::Nodes::And
          !node.children.empty? && node.children.all? { |child| tautology_predicate?(child) }
        when Arel::Nodes::Or
          node.children.any? { |child| tautology_predicate?(child) }
        when Arel::Nodes::BoundSqlLiteral
          constant_sql?(bulk_sql_structure(node), true)
        when Arel::Nodes::SqlLiteral
          constant_sql?(node.to_s, true)
        else
          false
        end
      end

      def contradiction_predicate?(node)
        case node
        when Arel::Nodes::False
          true
        when Arel::Nodes::Grouping
          contradiction_predicate?(node.expr)
        when Arel::Nodes::Not
          tautology_predicate?(node.expr)
        when Arel::Nodes::IsDistinctFrom
          node.left == node.right
        when Arel::Nodes::In
          empty_or_contradictory_in_rhs?(node.right)
        when Arel::Nodes::Equality
          bulk_unboundable?(node.right)
        when Arel::Nodes::Between
          inverted_between?(node)
        when Arel::Nodes::And
          node.children.any? { |child| contradiction_predicate?(child) } || contradictory_range_and?(node.children)
        when Arel::Nodes::Or
          !node.children.empty? && node.children.all? { |child| contradiction_predicate?(child) }
        when Arel::Nodes::BoundSqlLiteral
          constant_sql?(bulk_sql_structure(node), false)
        when Arel::Nodes::SqlLiteral
          constant_sql?(node.to_s, false)
        else
          false
        end
      end

      def empty_or_contradictory_in_rhs?(rhs)
        case rhs
        when Array
          rhs.empty? || rhs.all? { |v| bulk_unboundable?(v) }
        when Arel::SelectManager
          contradictory_select_statement?(rhs.ast)
        when Arel::Nodes::SelectStatement
          contradictory_select_statement?(rhs)
        else
          false
        end
      end

      def contradictory_select_statement?(stmt)
        return false unless stmt.cores.is_a?(Array) && !stmt.cores.empty?

        if stmt.limit && extract_bulk_scalar(stmt.limit.expr) == 0
          return true
        end

        stmt.cores.all? do |core|
          core.wheres.any? { |where_node| contradiction_predicate?(where_node) }
        end
      end

      def inverted_between?(node)
        rhs = node.right
        return false unless rhs.is_a?(Arel::Nodes::And) && rhs.children.size == 2

        low = extract_bulk_scalar(rhs.children[0])
        high = extract_bulk_scalar(rhs.children[1])
        return false if low.nil? || high.nil?

        cmp = low <=> high
        !cmp.nil? && cmp > 0
      rescue ArgumentError, TypeError
        false
      end

      def contradictory_range_and?(children)
        lowers = []
        uppers = []
        children.each do |child|
          case child
          when Arel::Nodes::GreaterThan
            val = extract_bulk_scalar(child.right)
            lowers << [child.left, val, true] unless val.nil?
          when Arel::Nodes::GreaterThanOrEqual
            val = extract_bulk_scalar(child.right)
            lowers << [child.left, val, false] unless val.nil?
          when Arel::Nodes::LessThan
            val = extract_bulk_scalar(child.right)
            uppers << [child.left, val, true] unless val.nil?
          when Arel::Nodes::LessThanOrEqual
            val = extract_bulk_scalar(child.right)
            uppers << [child.left, val, false] unless val.nil?
          end
        end

        lowers.any? do |l_attr, low, l_strict|
          uppers.any? do |u_attr, high, u_strict|
            next false unless l_attr == u_attr

            cmp = low <=> high
            next false if cmp.nil?

            cmp > 0 || (cmp == 0 && (l_strict || u_strict))
          rescue ArgumentError, TypeError
            false
          end
        end
      end

      def extract_bulk_scalar(node)
        raw = case node
        when Arel::Nodes::BindParam
          bv = node.value
          bv.respond_to?(:value) ? bv.value : bv
        when Arel::Nodes::Casted, Arel::Nodes::Quoted
          node.value
        else
          node
        end
        return raw if raw.is_a?(Numeric) || raw.is_a?(String) || raw.is_a?(Date) || raw.is_a?(Time)

        nil
      end

      # PostgreSQL permits dollar signs and all non-ASCII characters inside identifiers.
      IDENTIFIER_CHAR = /[\w$\P{ASCII}]/
      SQL_OR = /\G(?<!#{IDENTIFIER_CHAR})OR(?!#{IDENTIFIER_CHAR})/i
      SQL_AND = /\G(?<!#{IDENTIFIER_CHAR})AND(?!#{IDENTIFIER_CHAR})/i
      SQL_NOT = /\ANOT(?!#{IDENTIFIER_CHAR})/i
      DOLLAR_QUOTE_TAG = /\G(?<!#{IDENTIFIER_CHAR})\$(?:[a-zA-Z_\P{ASCII}][\w\P{ASCII}]*)?\$/
      private_constant :DOLLAR_QUOTE_TAG, :IDENTIFIER_CHAR, :SQL_OR, :SQL_AND, :SQL_NOT

      def bulk_sql_structure(node)
        node.parts.map { |part| part.is_a?(Arel::BindValue) ? "__vr_bind__" : part }.join
      end

      def normalize_sql_for_tautology(sql)
        text = strip_sql_comments_lexed(sql.to_s).strip
        loop do
          break unless text.start_with?("(") && text.end_with?(")") && balanced_outer_parens?(text)

          text = text[1..-2].strip
        end
        text
      end

      def strip_sql_comments_lexed(sql)
        out = +""
        i = 0
        len = sql.length
        while i < len
          ch = sql[i]
          if (ch == "E" || ch == "e") && sql[i + 1] == "'" && (i == 0 || !IDENTIFIER_CHAR.match?(sql[i - 1]))
            next_i = skip_escape_single_quoted_sql(sql, i + 2, len)
            out << sql[i...next_i]
            i = next_i
          elsif ch == "'"
            next_i = skip_single_quoted_sql(sql, i + 1, len)
            out << sql[i...next_i]
            i = next_i
          elsif ch == '"'
            next_i = skip_double_quoted_sql(sql, i + 1, len)
            out << sql[i...next_i]
            i = next_i
          elsif ch == "$" && (tag = match_dollar_quote_tag(sql, i))
            close_idx = sql.index(tag, i + tag.length)
            next_i = close_idx ? close_idx + tag.length : len
            out << sql[i...next_i]
            i = next_i
          elsif ch == "-" && sql[i + 1] == "-"
            nl = sql.index(/[\r\n]/, i + 2)
            out << " "
            i = nl ? nl + 1 : len
          elsif ch == "/" && sql[i + 1] == "*"
            out << " "
            i = skip_nested_block_comment(sql, i + 2, len)
          else
            out << ch
            i += 1
          end
        end
        out
      end

      def skip_escape_single_quoted_sql(sql, i, len)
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

      def skip_single_quoted_sql(sql, i, len)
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

      def skip_double_quoted_sql(sql, i, len)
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

      def match_dollar_quote_tag(sql, i)
        m = DOLLAR_QUOTE_TAG.match(sql, i)
        m ? m[0] : nil
      end

      def skip_nested_block_comment(sql, i, len)
        depth = 1
        while i < len && depth > 0
          if sql[i] == "/" && sql[i + 1] == "*"
            depth += 1
            i += 2
          elsif sql[i] == "*" && sql[i + 1] == "/"
            depth -= 1
            i += 2
          else
            i += 1
          end
        end
        i
      end

      def balanced_outer_parens?(text)
        depth = 0
        i = 0
        len = text.length
        while i < len
          ch = text[i]
          if (ch == "E" || ch == "e") && text[i + 1] == "'" && (i == 0 || !IDENTIFIER_CHAR.match?(text[i - 1]))
            i = skip_escape_single_quoted_sql(text, i + 2, len)
            next
          elsif ch == "'"
            i = skip_single_quoted_sql(text, i + 1, len)
            next
          elsif ch == '"'
            i = skip_double_quoted_sql(text, i + 1, len)
            next
          elsif ch == "$" && (tag = match_dollar_quote_tag(text, i))
            close_idx = text.index(tag, i + tag.length)
            i = close_idx ? close_idx + tag.length : len
            next
          elsif ch == "("
            depth += 1
          elsif ch == ")"
            depth -= 1
            return false if depth == 0 && i < len - 1
            return false if depth < 0
          end
          i += 1
        end
        depth == 0
      end

      # Unknown expressions prove neither truth nor falsehood, even under NOT.
      def constant_sql?(sql, expected)
        normalized = normalize_sql_for_tautology(sql)
        return false if normalized.empty?
        return expected if /\A(?:true|null\s+is\s+null)\z/i.match?(normalized)
        return !expected if /\A(?:false|null\s+is\s+not\s+null)\z/i.match?(normalized)

        if (m = /\A(-?\d+)\s*(=|!=|<>|<=|>=|<|>)\s*(-?\d+)\z/.match(normalized))
          return compare_int_tautology(m[1].to_i, m[2], m[3].to_i) == expected
        end

        if (m = /\A('(?:''|[^'])*')\s*(=|!=|<>)\s*('(?:''|[^'])*')\z/.match(normalized))
          result = (m[2] == "=") ? (m[1] == m[3]) : (m[1] != m[3])
          return result == expected
        end

        parts = split_top_level_sql(normalized, SQL_OR)
        if parts.length > 1
          return parts.any? { |part| constant_sql?(part, true) } if expected
          return parts.all? { |part| constant_sql?(part, false) }
        end

        parts = split_top_level_sql(normalized, SQL_AND)
        if parts.length > 1
          return parts.all? { |part| constant_sql?(part, true) } if expected
          return parts.any? { |part| constant_sql?(part, false) }
        end

        SQL_NOT.match?(normalized) && constant_sql?(normalized[3..], !expected)
      end

      def compare_int_tautology(left, op, right)
        case op
        when "=" then left == right
        when "!=", "<>" then left != right
        when "<" then left < right
        when ">" then left > right
        when "<=" then left <= right
        when ">=" then left >= right
        else false
        end
      end

      def split_top_level_sql(text, operator)
        parts = []
        depth = 0
        start = 0
        i = 0
        len = text.length
        while i < len
          ch = text[i]
          if (ch == "E" || ch == "e") && text[i + 1] == "'" && (i == 0 || !IDENTIFIER_CHAR.match?(text[i - 1]))
            i = skip_escape_single_quoted_sql(text, i + 2, len)
            next
          elsif ch == "'"
            i = skip_single_quoted_sql(text, i + 1, len)
            next
          elsif ch == '"'
            i = skip_double_quoted_sql(text, i + 1, len)
            next
          elsif ch == "$" && (tag = match_dollar_quote_tag(text, i))
            close_idx = text.index(tag, i + tag.length)
            i = close_idx ? close_idx + tag.length : len
            next
          elsif ch == "("
            depth += 1
          elsif ch == ")"
            depth -= 1
          elsif depth == 0 && (m = operator.match(text, i))
            parts << text[start...i]
            i += m[0].length
            start = i
            next
          end
          i += 1
        end
        parts << text[start..]
        parts
      end

      def bulk_unboundable?(value)
        value.respond_to?(:unboundable?) && value.unboundable?
      end
    end
  end
end
