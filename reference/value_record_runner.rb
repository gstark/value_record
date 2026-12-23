# frozen_string_literal: true

require "json"
require "reference/comparator"
require "reference/named_queries"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/scoping"
require "value_record/sql_expression"

class User < ValueRecord::Record
  extend ValueRecord::Persistence
  extend ValueRecord::Querying
  extend ValueRecord::Scoping

  self.table_name = "users"
  belongs_to :company
  has_many :posts

  scope :active, -> { where(active: true) }
  scope :for_company, ->(id) { where(company_id: id) }
end

class Company < ValueRecord::Record
  extend ValueRecord::Querying

  self.table_name = "companies"
  has_many :users
end

class Post < ValueRecord::Record
  extend ValueRecord::Querying

  self.table_name = "posts"
  belongs_to :user

  scope :published, -> { where(published: true) }
end

module ReferenceComparison
  class ValueRecordRunner
    # QueryEvent deliberately omits values. Keep the wire values local to this process.
    class RecordingAdapter < ValueRecord::Adapter
      def serialized_binds
        @serialized_binds ||= []
      end

      def execute(sql, binds = [], category: nil, schema: false, preparable: false)
        serialized_binds << binds if category == :select && !schema
        super
      end

      def execute_raw(sql, binds = [], category: nil, schema: false, preparable: false, &block)
        serialized_binds << binds if category == :select && !schema
        super
      end

      def execute_raw_pipeline(queries)
        # The adapter sends a single query through #execute_raw.
        queries.each { |_, binds| serialized_binds << binds } if queries.length > 1
        super
      end
    end

    # Existence checks compile directly, bypassing the relation executor.
    # Observe the compiler once in this subprocess, before it serializes binds.
    module RecordingCompiler
      def compile(ast_or_manager)
        unless RecordingCompiler.suppress_point_template?
          RecordingCompiler.queries << compile_with_bind_values(ast_or_manager)
        end
        super
      end

      def self.queries
        @queries ||= []
      end

      def self.suppress_point_template?
        @suppress_point_template == true
      end

      def self.with_suppressed_template
        previous = @suppress_point_template
        @suppress_point_template = true
        yield
      ensure
        @suppress_point_template = previous
      end
    end
    ValueRecord::Arel::Compiler.prepend(RecordingCompiler)

    module RecordingPointTemplates
      def execute_find_by_pk(relation, id)
        record_template(:with_find, relation) do |pk, pk_codec, find_sql|
          cast = pk_codec.cast(id, field: pk)
          next if cast.nil?

          bind = ValueRecord::Arel::BindValue.new(name: pk, value: cast, type: pk_codec)
          RecordingCompiler.queries << ValueRecord::Arel::CompiledQuery.new(sql: find_sql, binds: [bind].freeze)
        end
        super
      end

      def execute_first(relation)
        record_template(:with_first, relation) do |first_sql|
          RecordingCompiler.queries << ValueRecord::Arel::CompiledQuery.new(sql: first_sql, binds: [].freeze)
        end
        super
      end

      def execute_take(relation)
        record_template(:with_take, relation) do |take_sql|
          RecordingCompiler.queries << ValueRecord::Arel::CompiledQuery.new(sql: take_sql, binds: [].freeze)
        end
        super
      end

      private

      # A simple relation bypasses the compiler. Record what the compiler makes
      # of it, so that #run also proves that both give the same query.
      def compile_simple_relation(relation)
        super&.tap do
          RecordingCompiler.queries << @compiler.compile_with_bind_values(self.class.build_select_manager(relation))
        end
      end

      # Yields nothing when the table has no primary key.
      def record_template(method, relation, &block)
        metadata = @schema_cache.fetch(relation.table.name, primary_key: @primary_key)
        RecordingCompiler.with_suppressed_template do
          @point_templates.public_send(method, relation.model || @model, relation.table, metadata, @type_registry, @compiler, &block)
        end
      end
    end
    ValueRecord::Relation::Executor.prepend(RecordingPointTemplates)

    # The preloader writes its own SQL, with all keys in a single array bind.
    ArrayBind = Data.define(:value, :value_for_database)

    module RecordingPreloads
      private

      def build_any_query_spec(_reflection, _target_key, distinct_keys)
        super&.tap do |spec|
          bind = ArrayBind.new(value: distinct_keys, value_for_database: spec.bind)
          RecordingCompiler.queries << ValueRecord::Arel::CompiledQuery.from_trusted(spec.sql, [bind].freeze, true)
        end
      end
    end
    ValueRecord::Associations::Preloader.prepend(RecordingPreloads)

    def initialize(connection)
      @adapter = RecordingAdapter.from_connection(connection)
      [User, Company, Post].each do |model|
        model.adapter = @adapter
      end
    end

    def run(name)
      RecordingCompiler.queries.clear
      @adapter.serialized_binds.clear
      capture = @adapter.capture_queries(include_schema: true) do
        Normalizer.read(ValueRecord::RecordNotFound) do |shape|
          records = NamedQueries.run(name, candidate: true)
          next records unless records.is_a?(Array)

          shape[:class] = records.first.class.name unless records.empty?
          if name == "partial_users" || name == "users_joining_company_and_posts"
            shape[:deeply_frozen] = records.all? do |record|
              record.frozen? && record.to_h.frozen? && record.to_h.values.all?(&:frozen?)
            end
          end
          if name == "users_joining_company_and_posts"
            shape[:company_loaded] = records.any? { |record| record.association_loaded?(:company) }
            shape[:posts_loaded] = records.any? { |record| record.association_loaded?(:posts) }
          elsif name == "partial_users"
            user = records.fetch(0)
            shape[:reader_error] = Normalizer.error_class { user.first_name }
            shape[:fetch_error] = Normalizer.error_class { user.fetch(:first_name) }
            shape[:update_error] = Normalizer.error_class { User.update!(user) }
          end
          records.map(&:to_h)
        end
      end

      queries = capture.application_events.map.with_index do |event, index|
        compiled = RecordingCompiler.queries.fetch(index)
        binds = @adapter.serialized_binds.fetch(index)
        unless event.sql == compiled.sql && event.bind_count == binds.size && binds.eql?(compiled.binds.map(&:value_for_database))
          raise "Executed query differs from the compiled query"
        end
        Normalizer.value_record_query(event.sql, compiled.binds.map(&:value)).merge(serialized_binds: binds)
      end
      Normalizer.result("value_record", ValueRecord::VERSION, name, queries, capture.schema_events.size, capture.result)
    end
  end
end

begin
  result = TestSupport::TestDatabase.with_connection(ARGV.fetch(1)) do |conn|
    runner = ReferenceComparison::ValueRecordRunner.new(conn)
    name = ARGV.fetch(0)
    runner.run(name).merge(warm: runner.run(name))
  end
  fallback_methods = %i[find_by_sql connection default_scope before_save].select do |method|
    User.respond_to?(method) || User.all.respond_to?(method)
  end
  forbidden = %r{/(?:rails|active_?(?:record|model|support)|sequel)(?:/|\.rb|-[0-9])}
  forbidden_gems = Gem.loaded_specs.keys & %w[rails activerecord activemodel activesupport sequel]
  loaded = $LOADED_FEATURES.grep(forbidden).any? || forbidden_gems.any?
  abort "Unexpected dependency in ValueRecord" if loaded
  puts JSON.generate(result.merge(rails_loaded: loaded, forbidden_gems: forbidden_gems, fallback_methods: fallback_methods))
rescue => error
  abort "ValueRecord comparison failed (#{error.class})"
end
