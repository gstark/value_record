# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel/nodes/bound_sql_literal.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel and separated SQL text from PostgreSQL binds.

require "strscan"
require "value_record/arel/bind_value"
require "value_record/arel/errors"
require "value_record/arel/nodes/node_expression"
require "value_record/value_freezer"

module ValueRecord
  module Arel
    module Nodes
      class BoundSqlLiteral < NodeExpression
        attr_reader :sql_with_placeholders, :positional_binds, :named_binds, :parts

        def initialize(sql_with_placeholders, positional_binds, named_binds)
          unless sql_with_placeholders.is_a?(String) && sql_with_placeholders.valid_encoding? &&
              sql_with_placeholders.encoding.ascii_compatible? && !sql_with_placeholders.include?("\0")
            raise BindError, "SQL must be a valid string without null bytes"
          end

          @sql_with_placeholders = String.new(sql_with_placeholders).freeze
          @positional_binds = ValueFreezer.freeze_copy(positional_binds || [])
          @named_binds = ValueFreezer.freeze_copy(named_binds || {})
          if !@positional_binds.empty? && !@named_binds.empty?
            raise BindError, "cannot mix positional and named binds"
          end
          @parts = split_sql.freeze
          freeze
        end

        def hash
          [
            self.class,
            sql_with_placeholders,
            ValueEquality.hash_value(positional_binds),
            ValueEquality.hash_value(named_binds)
          ].hash
        end

        def eql?(other)
          other.instance_of?(self.class) &&
            sql_with_placeholders.eql?(other.sql_with_placeholders) &&
            ValueEquality.eql?(positional_binds, other.positional_binds) &&
            ValueEquality.eql?(named_binds, other.named_binds)
        end
        alias_method :==, :eql?

        def inspect
          "#<#{self.class} #{sql_with_placeholders.inspect}>"
        end

        private

        def split_sql
          used_names = {}
          index = 0
          parts = Scanner.new(sql_with_placeholders).split do |token|
            if token == "?"
              value = positional_binds.fetch(index) { raise BindError, "missing positional bind" }
              index += 1
            else
              name = token[1..]
              name = name.to_sym unless named_binds.key?(name)
              value = named_binds.fetch(name) { raise BindError, "missing bind for :#{name}" }
              used_names[name] = true
            end
            BindValue.wrap(value)
          end
          raise BindError, "unused positional binds" unless index == positional_binds.size
          raise BindError, "unused named binds" unless used_names.size == named_binds.size

          parts
        end

        # Scan once at construction. The visitor only assigns parameter numbers.
        class Scanner < StringScanner
          NON_VALUE_KEYWORDS = %w[
            AND AS BETWEEN BY CASE DISTINCT ELSE FROM GROUP HAVING ILIKE IN IS
            LIKE LIMIT NOT OFFSET ON OR ORDER SELECT SET THEN VALUES WHEN WHERE
          ].each_with_object({}) { |kw, hash| hash[kw] = true }.freeze
          private_constant :NON_VALUE_KEYWORDS

          def split
            parts = []
            start = 0
            each_placeholder do |token|
              parts << string.byteslice(start...pos - token.bytesize).freeze
              parts << yield(token)
              start = pos
            end

            tail = string.byteslice(start..)
            # Keep the next predicate or closing parenthesis outside the comment.
            tail << "\n" if @trailing_comment
            parts << tail.freeze
          end

          private

          def each_placeholder
            depth = 0
            bracket_depth = 0
            empty = true
            prev_was_value = false
            until eos?
              next if skip(/\s+/)
              if skip(/--[^\r\n]*/)
                @trailing_comment = eos?
                next
              end
              if skip(%r{/\*})
                skip_comment
                next
              end

              empty = false
              if skip_quoted
                prev_was_value = true
                next
              end
              if skip(/::+/)
                prev_was_value = false
                next
              end
              if (ident = scan(/[[:alpha:]_][[:word:]$]*/))
                prev_was_value = !NON_VALUE_KEYWORDS.key?(ident.upcase)
                next
              end
              if skip(/\d+(?:\.\d+)?/)
                prev_was_value = true
                next
              end

              if skip(/\(/)
                depth += 1
                prev_was_value = false
              elsif skip(/\)/)
                depth -= 1
                raise BindError, "unmatched closing parenthesis" if depth.negative?
                prev_was_value = true
              elsif skip(/\[/)
                bracket_depth += 1
                prev_was_value = false
              elsif skip(/\]/)
                bracket_depth -= 1 if bracket_depth > 0
                prev_was_value = true
              elsif skip(/;/)
                raise BindError, "statement separators are not allowed"
              elsif skip(/\$\d/)
                raise BindError, "use ? or :name instead of numbered parameters"
              elsif skip(/%(?:[{<])|#\{/)
                raise BindError, "SQL interpolation is not supported"
              elsif check(/%[sd]\b/)
                if prev_was_value
                  getch
                  prev_was_value = false
                else
                  raise BindError, "SQL interpolation is not supported"
                end
              elsif skip(/\?[\d?]/)
                raise BindError, "invalid positional placeholder"
              elsif bracket_depth > 0 && prev_was_value && skip(/:/)
                prev_was_value = false
              elsif (token = scan(/\?|:[A-Za-z_]\w*/))
                yield token
                prev_was_value = true
              else
                getch
                prev_was_value = false
              end
            end
            raise BindError, "SQL expression cannot be empty" if empty
            raise BindError, "unclosed parenthesis" unless depth.zero?
          end

          def skip_quoted
            if skip(/[eE]'/)
              skip(/(?:[^'\\]|\\.|'')*+'/m) or raise BindError, "unterminated escape string"
            elsif skip(/'/)
              skip(/(?:[^']|'')*+'/) or raise BindError, "unterminated string"
            elsif skip(/"/)
              skip(/(?:[^"]|"")*+"/) or raise BindError, "unterminated identifier"
            elsif (delimiter = scan(/\$(?:[[:alpha:]_][[:word:]]*)?\$/))
              skip_until(Regexp.new(Regexp.escape(delimiter))) or raise BindError, "unterminated dollar quote"
            end
          end

          def skip_comment
            depth = 1
            until depth.zero?
              skip_until(%r{/\*|\*/}) or raise BindError, "unterminated block comment"
              depth += (matched == "/*") ? 1 : -1
            end
          end
        end
        private_constant :Scanner
      end
    end
  end
end
