# frozen_string_literal: true

require "value_record/arel/bind_value"
require "value_record/arel/quoter"
require "value_record/arel/tree_manager"
require "value_record/arel/visitors/postgresql"
require "value_record/value_freezer"

module ValueRecord
  module Arel
    EMPTY_BINDS = [].freeze
    private_constant :EMPTY_BINDS

    # Immutable compiled PostgreSQL statement with ordered positional bind values.
    CompiledQuery = Data.define(:sql, :binds, :preparable) do
      def self.from_trusted(sql, binds, preparable = true)
        new(sql: sql, binds: binds, preparable: !!preparable, trusted: true)
      end

      def initialize(sql:, binds:, preparable: true, trusted: false)
        if trusted
          super(sql: sql, binds: binds, preparable: !!preparable)
          return
        end

        frozen_sql = sql.frozen? ? sql : sql.dup.freeze
        frozen_binds = if binds.empty?
          EMPTY_BINDS
        else
          binds.map { |bind| bind.is_a?(BindValue) ? bind : ValueFreezer.freeze_copy(bind) }.freeze
        end
        super(sql: frozen_sql, binds: frozen_binds, preparable: !!preparable)
      end

      def preparable?
        preparable
      end

      def inspect
        "#<#{self.class} sql=#{sql.inspect} bind_count=#{binds.length}>"
      end
      alias_method :to_s, :inspect
    end

    # Compiles ValueRecord::Arel ASTs and TreeManagers into PostgreSQL SQL and ordered binds.
    class Compiler
      class PostgreSQLCollector
        PLACEHOLDERS = Array.new(1024) { |i| "$#{i + 1}".freeze }.freeze
        EMPTY_BINDS = [].freeze
        private_constant :PLACEHOLDERS, :EMPTY_BINDS

        attr_accessor :retryable, :preparable
        attr_reader :binds

        def initialize(unwrap:)
          @sql = +""
          @binds = nil
          @unwrap = unwrap
          @retryable = true
          @preparable = true
          @trusted_binds = true
        end

        def <<(str)
          @sql << str
          self
        end

        def add_bind(bind)
          binds = (@binds ||= [])
          index = binds.length
          unwrapped = unwrap_bind(bind)
          if @trusted_binds
            @trusted_binds = trusted_bind_value?(bind, unwrapped)
          end
          binds << unwrapped
          @sql << (PLACEHOLDERS[index] || "$#{index + 1}")
          self
        end

        def add_binds(binds, _proc_for_binds = nil)
          last = binds.length - 1
          binds.each_with_index do |bind, i|
            add_bind(bind)
            @sql << ", " unless i == last
          end
          self
        end

        def to_compiled_query
          frozen_sql = @sql.freeze
          frozen_binds = @binds ? @binds.freeze : EMPTY_BINDS
          if @trusted_binds
            CompiledQuery.from_trusted(frozen_sql, frozen_binds, @preparable != false)
          else
            CompiledQuery.new(sql: frozen_sql, binds: frozen_binds, preparable: @preparable != false)
          end
        end

        private

        def trusted_bind_value?(raw_bind, unwrapped)
          return true if unwrapped.nil? || unwrapped.equal?(true) || unwrapped.equal?(false) || unwrapped.is_a?(Integer) || unwrapped.is_a?(Float)
          return true if unwrapped.is_a?(BindValue)
          return false unless raw_bind.is_a?(BindValue) && unwrapped.instance_of?(String) && unwrapped.frozen?

          defined?(Types) && Types.trusted_builtin_codec?(raw_bind.type)
        end

        def unwrap_bind(bind)
          return bind unless @unwrap
          return bind.value_for_database if bind.is_a?(BindValue) || bind.respond_to?(:value_for_database)

          bind
        end
      end
      private_constant :PostgreSQLCollector

      def self.default
        @default ||= new(quoter: Quoter.default)
      end

      def self.relation_default
        @relation_default ||= new(quoter: Quoter.default, bind_casted_literals: true)
      end

      def self.compile(ast_or_manager, quoter: Quoter.default, bind_casted_literals: false)
        if quoter.equal?(Quoter.default)
          return bind_casted_literals ? relation_default.compile(ast_or_manager) : default.compile(ast_or_manager)
        end

        new(quoter: quoter, bind_casted_literals: bind_casted_literals).compile(ast_or_manager)
      end

      def self.compile_with_bind_values(ast_or_manager, quoter: Quoter.default, bind_casted_literals: false)
        if quoter.equal?(Quoter.default)
          return bind_casted_literals ? relation_default.compile_with_bind_values(ast_or_manager) : default.compile_with_bind_values(ast_or_manager)
        end

        new(quoter: quoter, bind_casted_literals: bind_casted_literals).compile_with_bind_values(ast_or_manager)
      end

      def initialize(quoter: Quoter.default, bind_casted_literals: false)
        @visitor = Visitors::PostgreSQL.new(quoter, bind_casted_literals: bind_casted_literals)
      end

      def compile(ast_or_manager)
        accept_ast(ast_or_manager, unwrap: true)
      end

      def compile_with_bind_values(ast_or_manager)
        accept_ast(ast_or_manager, unwrap: false)
      end

      private

      def accept_ast(ast_or_manager, unwrap:)
        node = ast_or_manager.is_a?(TreeManager) ? ast_or_manager.ast : ast_or_manager
        collector = PostgreSQLCollector.new(unwrap: unwrap)
        @visitor.accept(node, collector)
        collector.to_compiled_query
      end
    end
  end
end
