# frozen_string_literal: true

require "bundler"
require "json"
require "open3"
require "support/fixtures"
require "time"

module ReferenceComparison
  module Normalizer
    def self.normalize_sql(sql)
      # Keep literals and quoted identifiers intact, including their whitespace.
      tokens = sql.strip.scan(/'(?:''|[^'])*'|"(?:""|[^"])*"|\w+|\s+|./)
      aliases = {}
      tokens.each_with_index do |token, index|
        next unless index >= 2

        previous = tokens[index - 2]
        implicit = previous == ")" || (index >= 4 && tokens[index - 4].match?(/\A(?:FROM|JOIN)\z/i))
        next unless previous.casecmp?("AS") || implicit

        if token.match?(/\A"?t\d+_r\d+"?\z/)
          aliases[token] ||= token.sub(/t\d+_r\d+/, "t0_r#{aliases.size}")
        elsif token.match?(/\A"?\w*_t\d+"?\z/)
          aliases[token] ||= token.sub(/_t\d+(?="?\z)/, "_t#{aliases.size}")
        end
      end
      tokens.map { |token| token.match?(/\A\s/) ? " " : aliases.fetch(token, token) }.join
    end

    def self.typed(value)
      type = value.class.name
      value = value.getutc.iso8601(value.nsec.zero? ? 0 : 9) if value.is_a?(Time)
      {type: type, value: value}
    end

    def self.query(sql, binds)
      {sql: normalize_sql(sql), binds: binds.map { |bind| typed(bind) }}
    end

    def self.result(engine, version, name, queries, not_found)
      begin
        rows = yield
      rescue not_found => exception
        rows = []
        error = {kind: "record_not_found", class: exception.class.name}
      end
      {
        engine: engine, version: version, query_name: name,
        query_count: queries.size, queries: queries,
        rows: rows.map { |row| row.transform_values { |value| typed(value) } },
        error: error
      }
    end
  end

  module Comparator
    ROOT = File.expand_path("..", __dir__)
    Result = Data.define(:reference, :candidate, :differences) do
      def match?
        differences.empty?
      end
    end

    def self.run_pair(query_name, database_name:, candidate_query: query_name)
      TestSupport::TestDatabase.setup!(database_name)
      TestSupport::TestDatabase.with_connection(database_name) { |conn| TestSupport::Fixtures.seed!(conn) }

      reference = run("active_record", query_name, database_name)
      candidate = run("value_record", candidate_query, database_name)
      compare(reference, candidate)
    rescue PG::Error
      raise "Could not prepare the comparison database", cause: nil
    end

    def self.compare(reference, candidate)
      differences = []
      expected = reference.dig("error", "kind")
      actual = candidate.dig("error", "kind")
      differences << {field: :error, reference: expected, candidate: actual} unless expected == actual
      expected_count = reference.fetch("query_count")
      actual_count = candidate.fetch("query_count")
      unless expected_count.eql?(actual_count)
        differences << {field: :query_count, reference: expected_count, candidate: actual_count}
      end

      binds = [reference, candidate].map { |output| output.fetch("queries").map { |query| query.fetch("binds") } }
      differences.concat(sequence_differences(:binds, *binds))
      differences.concat(sequence_differences(:rows, reference.fetch("rows"), candidate.fetch("rows")))
      Result.new(reference, candidate, differences.freeze)
    end

    def self.sequence_differences(field, reference, candidate)
      # An insertion can shift the index of every remaining row.
      left = reference.dup
      right = candidate.dup
      while !left.empty? && !right.empty? && left.last.eql?(right.last)
        left.pop
        right.pop
      end
      [left.size, right.size].max.times.filter_map do |index|
        {field: field, index: index, reference: left[index], candidate: right[index]} unless left[index].eql?(right[index])
      end
    end
    private_class_method :sequence_differences

    def self.run(engine, query_name, database_name)
      reference = engine == "active_record"
      gemfile = reference ? "gemfiles/reference.gemfile" : "Gemfile"
      env = {"BUNDLE_GEMFILE" => File.join(ROOT, gemfile), "RUBYOPT" => ""}
      command = reference ? ["bundle", "exec", RbConfig.ruby] : [RbConfig.ruby, "-rbundler/setup", "-I#{ROOT}/lib"]
      runner = File.join(__dir__, "#{engine}_runner.rb")
      stdout, _, status = Bundler.with_unbundled_env do
        Open3.capture3(env, *command, "-I#{ROOT}/spec", "-I#{ROOT}", runner, query_name.to_s, database_name)
      end
      raise "#{engine} runner failed" unless status.success?

      JSON.parse(stdout)
    rescue JSON::ParserError
      raise "#{engine} runner returned invalid JSON", cause: nil
    end
    private_class_method :run
  end
end
