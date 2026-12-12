# frozen_string_literal: true

require "json"
require "reference/comparator"
require "reference/named_queries"
require "support/test_database"
require "value_record"

class User < ValueRecord::Record
  extend ValueRecord::Querying

  self.table_name = "users"
end

class Company < ValueRecord::Record
  extend ValueRecord::Querying

  self.table_name = "companies"
end

class Post < ValueRecord::Record
  extend ValueRecord::Querying

  self.table_name = "posts"
end

module ReferenceComparison
  class ValueRecordRunner
    # QueryEvent deliberately omits values. Keep the wire values local to this process.
    class RecordingAdapter < ValueRecord::Adapter
      def serialized_binds
        @serialized_binds ||= []
      end

      def execute(sql, binds = [], category: nil, schema: false)
        serialized_binds << binds if category == :select && !schema
        super
      end
    end

    def initialize(connection)
      @adapter = RecordingAdapter.from_connection(connection)
      @compiled = []
      [User, Company, Post].each do |model|
        model.adapter = @adapter
        executor = model.query_executor
        model.query_executor = lambda do |relation|
          # Observe the cast values before serialization, including find("42").
          manager = ValueRecord::Relation::Executor.build_select_manager(relation)
          @compiled << ValueRecord::Arel::Compiler.compile_with_bind_values(manager)
          executor.call(relation)
        end
      end
    end

    def run(name)
      @compiled.clear
      @adapter.serialized_binds.clear
      capture = @adapter.capture_queries(include_schema: true) do
        Normalizer.read(ValueRecord::RecordNotFound) do
          NamedQueries.run(name, candidate: true).map(&:to_h)
        end
      end

      queries = capture.application_events.map.with_index do |event, index|
        compiled = @compiled.fetch(index)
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
  forbidden = %r{/(?:rails|active_?(?:record|model|support)|sequel)(?:/|\.rb|-[0-9])}
  abort "Unexpected dependency in ValueRecord" if $LOADED_FEATURES.grep(forbidden).any?
  puts JSON.generate(result.merge(rails_loaded: false))
rescue => error
  abort "ValueRecord comparison failed (#{error.class})"
end
