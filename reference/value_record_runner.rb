# frozen_string_literal: true

require "json"
require "pg"
require "reference/comparator"
require "reference/named_queries"
require "support/test_database"
require "value_record"

module ReferenceComparison
  class ValueRecordRunner
    def initialize(connection)
      @connection = connection
      @connection.type_map_for_results = PG::BasicTypeMapForResults.new(connection)
      @queries = []
    end

    def run(name)
      Normalizer.result("value_record", ValueRecord::VERSION, name, @queries, ValueRecord::RecordNotFound) do
        NamedQueries.run(name, self, candidate: true)
      end
    end

    def find_user(id)
      rows = query("SELECT * FROM users WHERE id = $1 LIMIT $2", [id, 1])
      raise ValueRecord::RecordNotFound if rows.empty?

      rows
    end

    def active_users(require_email:)
      sql = +"SELECT * FROM users WHERE active = $1"
      sql << " AND email IS NOT NULL" if require_email
      query("#{sql} ORDER BY id ASC", [true])
    end

    private

    def query(sql, binds)
      @queries << Normalizer.query(sql, binds)
      @connection.exec_params(sql, binds, &:to_a)
    end
  end
end

begin
  result = TestSupport::TestDatabase.with_connection(ARGV.fetch(1)) do |conn|
    ReferenceComparison::ValueRecordRunner.new(conn).run(ARGV.fetch(0))
  end
  forbidden = %r{/(?:rails|active_?(?:record|model|support)|sequel)(?:/|\.rb|-[0-9])}
  abort "Unexpected dependency in ValueRecord" if $LOADED_FEATURES.grep(forbidden).any?
  puts JSON.generate(result.merge(rails_loaded: false))
rescue => error
  abort "ValueRecord comparison failed (#{error.class})"
end
