# frozen_string_literal: true

require "strscan"
require "value_record/types/codec"
require "value_record/types/errors"
require "value_record/value_freezer"

module ValueRecord
  module Types
    class ArrayCodec < Codec
      class DimensionalArray < Array
        attr_reader :pg_dimensions

        def initialize(elements, pg_dimensions:)
          super(ValueFreezer.freeze_copy(elements))
          @pg_dimensions = pg_dimensions
          freeze
        end

        def eql?(other)
          other.instance_of?(self.class) && @pg_dimensions == other.pg_dimensions && super
        end

        def hash
          [self.class, @pg_dimensions, super].hash
        end
      end

      def self.dimensional_array?(value)
        value.is_a?(DimensionalArray)
      end

      def self.pg_dimensions(value)
        value.is_a?(DimensionalArray) ? value.pg_dimensions : nil
      end

      NEEDS_QUOTING = /[{}",\\\s]/
      MAX_DEPTH = 64
      private_constant :DimensionalArray, :NEEDS_QUOTING, :MAX_DEPTH

      attr_reader :element_codec, :dimensions

      def initialize(element_codec:, type_name: :"_#{element_codec.type_name}", dimensions: nil)
        unless element_codec.is_a?(Codec) && element_codec.frozen?
          raise ArgumentError, "Expected a frozen ValueRecord::Types::Codec"
        end
        if !dimensions.nil? && !(dimensions.is_a?(Integer) && dimensions.positive?)
          raise ArgumentError, "dimensions must be nil or a positive Integer"
        end

        @element_codec = element_codec
        @dimensions = dimensions
        super(type_name)
      end

      def json_element?
        defined?(JsonCodec) && @element_codec.is_a?(JsonCodec)
      end

      def with_dimensions(dims)
        return self if dims == @dimensions

        self.class.new(element_codec: @element_codec, type_name: @type_name, dimensions: dims)
      end

      def cast(value, field: nil)
        return nil if value.nil?
        raise CastError.new(type_name:, field:) unless value.is_a?(Array)

        coerced = if json_element?
          depth = effective_json_pg_depth(value)
          cast_json_array(value, depth:, field:)
        else
          validate_rectangular!(value, field:)
          map_leaves(value) { |item| cast_leaf(item, field:) }
        end

        if json_element? && coerced.is_a?(Array) && !coerced.empty?
          depth = effective_json_pg_depth(value)
          if depth > 1
            return DimensionalArray.new(ValueFreezer.freeze_copy(coerced), pg_dimensions: depth)
          end
        end

        ValueFreezer.freeze_copy(coerced)
      end

      def serialize(value, field: nil)
        return nil if value.nil?

        canonical = cast(value, field:)
        encode_array(canonical, field:)
      end

      def deserialize(value, field: nil)
        return nil if value.nil?

        decoded = case value
        when Array
          deserialize_array(value, field:)
        when String
          parsed = parse_pg_array(value, field:)
          validate_rectangular!(parsed, field:)
          mapped = map_leaves(parsed) { |item| deserialize_leaf(item, field:) }
          if json_element? && !mapped.empty?
            pg_depth = parsed_nesting_depth(parsed)
            if pg_depth > 1
              return DimensionalArray.new(ValueFreezer.freeze_copy(mapped), pg_dimensions: pg_depth)
            end
          end
          mapped
        else
          raise CastError.new(type_name:, field:)
        end

        if json_element? && value.is_a?(DimensionalArray) && value.pg_dimensions > 1 && !decoded.empty?
          return DimensionalArray.new(ValueFreezer.freeze_copy(decoded), pg_dimensions: value.pg_dimensions)
        end

        ValueFreezer.freeze_copy(decoded)
      end

      private

      def deserialize_array(value, field:)
        if json_element?
          depth = effective_json_pg_depth(value)
          deserialize_json_array(value, depth:, field:)
        else
          validate_rectangular!(value, field:)
          map_leaves(value) { |item| deserialize_leaf(item, field:) }
        end
      end

      def json_pg_dimensions
        (@dimensions && @dimensions > 1) ? @dimensions : 1
      end

      def effective_json_pg_depth(array)
        return array.pg_dimensions if array.is_a?(DimensionalArray) && array.pg_dimensions > 1

        json_pg_dimensions
      end

      def parsed_nesting_depth(parsed)
        depth = 0
        current = parsed
        while current.is_a?(Array)
          depth += 1
          break if current.empty?

          current = current.first
        end
        depth
      end

      def cast_json_array(array, depth:, field:)
        return [] if array.empty?

        leaf_memo = {}.compare_by_identity
        if depth <= 1
          return array.map { |item| cast_json_leaf(item, field:, memo: leaf_memo) }
        end

        validate_rectangular_to_depth!(array, depth:, field:)
        map_at_depth(array, depth) { |item| cast_json_leaf(item, field:, memo: leaf_memo) }
      end

      def cast_json_leaf(item, field:, memo:)
        return nil if item.nil?

        @element_codec.cast(item, field:, memo:)
      rescue RangeError
        raise RangeError.new(type_name:, field:), cause: nil
      rescue CastError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def deserialize_json_array(array, depth:, field:)
        return [] if array.empty?
        return array.map { |item| deserialize_leaf(item, field:) } if depth <= 1

        validate_rectangular_to_depth!(array, depth:, field:)
        map_at_depth(array, depth) { |item| deserialize_leaf(item, field:) }
      end

      def map_at_depth(array, depth, &block)
        return array.map(&block) if depth <= 1

        array.map { |item| map_at_depth(item, depth - 1, &block) }
      end

      def validate_rectangular_to_depth!(array, depth:, field:)
        measure_shape_to_depth(array, depth:, field:, visiting: {}.compare_by_identity, memo: {}.compare_by_identity)
      end

      def measure_shape_to_depth(array, depth:, field:, visiting:, memo:)
        return memo[array] if memo.key?(array)
        if visiting.key?(array)
          raise CyclicValueError, "cyclic record value involving Array"
        end
        return [array.length] if depth <= 1

        visiting[array] = true
        begin
          expected_subshape = nil
          array.each do |item|
            raise CastError.new(type_name:, field:) unless item.is_a?(Array) && !item.empty?

            subshape = measure_shape_to_depth(item, depth: depth - 1, field:, visiting:, memo:)
            expected_subshape ||= subshape
            raise CastError.new(type_name:, field:) unless subshape == expected_subshape
          end

          memo[array] = [array.length, *expected_subshape]
        ensure
          visiting.delete(array)
        end
      end

      def cast_leaf(item, field:)
        return nil if item.nil?

        @element_codec.cast(item, field:)
      rescue RangeError
        raise RangeError.new(type_name:, field:), cause: nil
      rescue CastError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def deserialize_leaf(item, field:)
        return nil if item.nil?

        @element_codec.deserialize(item, field:)
      rescue RangeError
        raise RangeError.new(type_name:, field:), cause: nil
      rescue CastError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def map_leaves(array, memo = {}.compare_by_identity, &block)
        return memo[array] if memo.key?(array)

        memo[array] = array.map { |item| item.is_a?(Array) ? map_leaves(item, memo, &block) : yield(item) }
      end

      def encode_array(array, field:, pg_depth: json_element? ? effective_json_pg_depth(array) : nil)
        elements = array.map do |item|
          if item.is_a?(Array) && (pg_depth.nil? || pg_depth > 1)
            encode_array(item, field:, pg_depth: pg_depth ? pg_depth - 1 : nil)
          elsif item.nil?
            "NULL"
          else
            encoded = @element_codec.serialize(item, field:)
            quote_element(encoded)
          end
        end

        "{#{elements.join(",")}}"
      rescue RangeError
        raise RangeError.new(type_name:, field:), cause: nil
      rescue CastError
        raise CastError.new(type_name:, field:), cause: nil
      end

      def quote_element(encoded)
        if encoded.empty? || encoded.casecmp?("NULL") || NEEDS_QUOTING.match?(encoded)
          escaped = encoded.gsub(/[\\"]/) { |char| "\\#{char}" }
          "\"#{escaped}\""
        else
          encoded
        end
      end

      def validate_rectangular!(array, field:)
        return if array.empty?

        measure_shape(array, field:, visiting: {}.compare_by_identity, memo: {}.compare_by_identity)
      end

      def measure_shape(array, field:, visiting:, memo:, depth: 1)
        raise CastError.new(type_name:, field:) if depth > MAX_DEPTH
        return memo[array] if memo.key?(array)
        if visiting.key?(array)
          raise CyclicValueError, "cyclic record value involving Array"
        end

        visiting[array] = true
        begin
          has_nested = array.any?(Array)
          return memo[array] = [array.length] unless has_nested

          expected_subshape = nil
          array.each do |item|
            # PostgreSQL forbids mixing sub-arrays with leaves and empty inner sub-arrays.
            raise CastError.new(type_name:, field:) unless item.is_a?(Array) && !item.empty?

            subshape = measure_shape(item, field:, visiting:, memo:, depth: depth + 1)
            expected_subshape ||= subshape
            raise CastError.new(type_name:, field:) unless subshape == expected_subshape
          end

          memo[array] = [array.length, *expected_subshape]
        ensure
          visiting.delete(array)
        end
      end

      def parse_pg_array(value, field:)
        text = value.encode(Encoding::UTF_8)
        raise CastError.new(type_name:, field:) unless text.valid_encoding?

        Parser.new(text, type_name:, field:).parse
      rescue EncodingError
        raise CastError.new(type_name:, field:), cause: nil
      end

      class Parser
        WHITESPACE = /[ \t\n\r\v\f]+/
        DIMENSION_PREFIX = /(?:\[[+-]?\d+:[+-]?\d+\])+[ \t\n\r\v\f]*=/
        QUOTED_RUN = /[^"\\]+/
        UNQUOTED_RUN = /[^,}"{\\ \t\n\r\v\f]+/

        def initialize(source, type_name:, field:)
          @scanner = StringScanner.new(source)
          @type_name = type_name
          @field = field
        end

        def parse
          skip_whitespace
          if @scanner.skip(DIMENSION_PREFIX)
            skip_whitespace
          end
          fail_parse! unless @scanner.peek(1) == "{"
          result = parse_array(depth: 1)
          skip_whitespace
          fail_parse! unless @scanner.eos?
          all_empty_arrays?(result) ? [] : result
        end

        private

        def all_empty_arrays?(value)
          return false unless value.is_a?(Array)
          return true if value.empty?

          value.all? { |item| all_empty_arrays?(item) }
        end

        def parse_array(depth:)
          fail_parse! if depth > MAX_DEPTH
          fail_parse! unless @scanner.skip("{")
          skip_whitespace

          return [] if @scanner.skip("}")

          elements = []
          loop do
            skip_whitespace
            next_char = @scanner.peek(1)
            fail_parse! if next_char.nil? || next_char == "," || next_char == "}"

            elements << case next_char
            when "{" then parse_array(depth: depth + 1)
            when '"' then parse_quoted
            else parse_unquoted
            end

            skip_whitespace
            if @scanner.skip(",")
              next
            elsif @scanner.skip("}")
              break
            else
              fail_parse!
            end
          end

          elements
        end

        def parse_quoted
          fail_parse! unless @scanner.skip('"')
          buffer = +""

          loop do
            fail_parse! if @scanner.eos?

            if (chunk = @scanner.scan(QUOTED_RUN))
              buffer << chunk
            elsif @scanner.skip('"')
              return buffer
            elsif @scanner.skip("\\")
              escaped = @scanner.getch
              fail_parse! if escaped.nil?
              buffer << escaped
            else
              fail_parse!
            end
          end
        end

        def parse_unquoted
          buffer = +""
          pending_whitespace = +""
          had_escape = false

          until @scanner.eos?
            if (chunk = @scanner.scan(UNQUOTED_RUN))
              buffer << pending_whitespace << chunk
              pending_whitespace.clear
            elsif (whitespace = @scanner.scan(WHITESPACE))
              pending_whitespace << whitespace
            elsif @scanner.skip("\\")
              escaped = @scanner.getch
              fail_parse! if escaped.nil?
              buffer << pending_whitespace << escaped
              pending_whitespace.clear
              had_escape = true
            elsif @scanner.peek(1) == "," || @scanner.peek(1) == "}"
              break
            else
              fail_parse!
            end
          end

          fail_parse! if buffer.empty? && !had_escape
          return nil if !had_escape && buffer.casecmp?("NULL")

          buffer
        end

        def skip_whitespace
          @scanner.skip(WHITESPACE)
        end

        def fail_parse!
          raise CastError.new(type_name: @type_name, field: @field)
        end
      end
      private_constant :Parser
    end
  end
end
