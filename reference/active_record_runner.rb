# frozen_string_literal: true

require "active_record"
require "json"
require "reference/comparator"
require "reference/named_queries"
require "support/test_database"

abort "Unexpected Active Record version" unless ActiveRecord.version.to_s == "8.1.4.1"

class Company < ActiveRecord::Base
end

class User < ActiveRecord::Base
end

class Post < ActiveRecord::Base
end

module ReferenceComparison
  module ActiveRecordRunner
    def self.run(name, database)
      options = TestSupport::TestDatabase.with_connection(database) { |conn| conn.conninfo_hash.compact }
      ActiveRecord.default_timezone = :utc
      ActiveRecord::Base.establish_connection(options.merge(adapter: "postgresql", variables: {timezone: "UTC"}))

      read(name).merge(warm: read(name))
    ensure
      ActiveRecord::Base.connection_pool.disconnect! if ActiveRecord::Base.connected?
    end

    def self.read(name)
      queries = []
      schema_count = 0
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
        payload = event.payload
        if payload[:name] == "SCHEMA"
          schema_count += 1
          next
        end

        binds = payload.fetch(:binds).map(&:value_for_database)
        queries << Normalizer.query(payload.fetch(:sql), binds)
      end
      outcome = Normalizer.read(ActiveRecord::RecordNotFound) do
        NamedQueries.run(name).map(&:attributes)
      end
      Normalizer.result("active_record", ActiveRecord.version.to_s, name, queries, schema_count, outcome)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscription) if subscription
    end
  end
end

begin
  puts JSON.generate(ReferenceComparison::ActiveRecordRunner.run(*ARGV))
rescue => error
  abort "Active Record comparison failed (#{error.class})"
end
