# frozen_string_literal: true

require "bigdecimal"
require "bundler"
require "json"
require "open3"
require "support/fixtures"
require "time"

module ReferenceComparison
  module Normalizer
    # Scalar readers and batches can return arrays, just like record queries.
    Values = Data.define(:value)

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
      encoded = case value
      when Time then value.getutc.iso8601(value.nsec.zero? ? 0 : 9)
      when BigDecimal then value.to_s("F")
      when Array then value.map { |item| typed(item) }
      when Hash
        # JSON object keys lose nil and composite group keys. SQL groups are unordered.
        value.map { |key, item| {key: typed(key), value: typed(item)} }.sort_by { |pair| JSON.generate(pair[:key]) }
      else value
      end
      {type: value.class.name, value: encoded}
    end

    def self.query(sql, binds)
      {sql: normalize_sql(sql), binds: binds.map { |bind| typed(bind) }}
    end

    def self.value_record_query(sql, binds)
      # Rails binds pagination. ValueRecord emits trailing integer literals.
      binds = binds.dup
      normalized = sql.sub(/(?: LIMIT \d+)?(?: OFFSET \d+)?\z/) do |pagination|
        pagination.gsub(/\d+/) do |value|
          binds << Integer(value, 10)
          "$#{binds.size}"
        end
      end
      query(normalized, binds).merge(executed_sql: sql)
    end

    # Rescue inside the capture so a finder miss retains its SQL and events.
    def self.read(not_found)
      shape = {}
      result = yield(shape)
      return {rows: [], error: nil, calculation: typed(result.value)} if result.is_a?(Values)

      rows = result.map { |row| row.transform_values { |value| typed(value) } }
      {rows: rows, error: nil, shape: shape}
    rescue not_found => exception
      {rows: [], error: {kind: "record_not_found", class: exception.class.name}}
    rescue ArgumentError => exception
      {rows: [], error: {kind: "argument_error", class: exception.class.name, message: exception.message}}
    end

    def self.error_class
      yield
      nil
    rescue => exception
      exception.class.name
    end

    def self.result(engine, version, name, queries, schema_count, outcome)
      {
        engine: engine, version: version, query_name: name,
        query_count: queries.size, application_query_count: queries.size,
        schema_query_count: schema_count, queries: queries, **outcome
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
      differences = read_differences(reference, candidate)
      if reference.key?("warm") || candidate.key?("warm")
        warm = read_differences(reference.fetch("warm"), candidate.fetch("warm"), warm: true)
        differences.concat(warm.map { |difference| difference.merge(warm: true) })
      end
      Result.new(reference, candidate, differences.freeze)
    end

    def self.read_differences(reference, candidate, warm: false)
      differences = []
      # Both engines raise their own RecordNotFound class for the same miss.
      expected = reference.dig("error", "kind")
      actual = candidate.dig("error", "kind")
      differences << {field: :error, reference: expected, candidate: actual} unless expected == actual

      %w[query_count application_query_count].each do |field|
        expected = reference.fetch(field)
        actual = candidate.fetch(field)
        differences << {field: field.to_sym, reference: expected, candidate: actual} unless expected.eql?(actual)
      end

      unless reference["calculation"].eql?(candidate["calculation"])
        differences << {field: :calculation, reference: reference["calculation"], candidate: candidate["calculation"]}
      end

      # Rails counts connection setup. ValueRecord reads each table once.
      expected_schema = warm ? 0 : cold_schema_count(candidate["query_name"])
      actual_schema = candidate.fetch("schema_query_count")
      unless expected_schema.eql?(actual_schema)
        differences << {field: :schema_query_count, expected: expected_schema, candidate: actual_schema}
      end

      %w[sql binds].each do |field|
        sequences = [reference, candidate].map { |output| output.fetch("queries").map { |query| query.fetch(field) } }
        differences.concat(sequence_differences(field.to_sym, *sequences))
      end
      differences.concat(sequence_differences(:rows, reference.fetch("rows"), candidate.fetch("rows")))
      differences
    end
    private_class_method :read_differences

    def self.cold_schema_count(name)
      case name
      when "included_users", "north_press_posts", "companies_with_published_posts" then 3
      when "included_authors" then 2
      when "exists", "any_users", "none_users", "empty_users", "pluck_email", "pluck_contacts",
           "pluck_replaces_select", "pluck_distinct", "pick_email", "pick_contact", "ordered_each", "implicit_company_join",
           "no_users", "incompatible_or", "incompatible_and", "raw_where", "raw_select", "raw_order",
           "user_count", "email_count", "distinct_company_count", "limited_user_count", "minimum_user_id",
           "limited_user_id_minimum", "limited_user_id_maximum", "limited_user_id_average",
           "maximum_user_id", "average_user_id", "average_float_id", "minimum_first_name", "latest_user_creation",
           "users_per_company", "users_per_company_and_status", "companies_with_multiple_users",
           "minimum_user_id_per_company", "average_user_id_per_company" then 0
      when "active_posts", "inactive_posts", "no_author_posts", "north_press_users", "active_north_press_users",
           "users_with_null_post_id", "published_post_authors", "users_missing_company",
           "joined_contacts", "users_joining_company_and_posts", "post_id_sum_per_company" then 2
      else 1
      end
    end
    private_class_method :cold_schema_count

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
      command = [RbConfig.ruby]
      command.push("-rbundler/setup", "-I#{ROOT}/lib") unless reference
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
