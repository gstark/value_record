# frozen_string_literal: true

require "bundler"

# Resolve the separate reference Gemfile without creating a lockfile.
Bundler::Definition.no_lock = true
Bundler.ui.silence { Bundler.setup }

require "active_record"
require "json"
require "reference/comparator"
require "reference/named_queries"
require "support/test_database"

abort "Unexpected Active Record version" unless ActiveRecord.version.to_s == "8.1.4.1"

class Company < ActiveRecord::Base
  has_many :users
end

class User < ActiveRecord::Base
  belongs_to :company
  has_many :posts

  scope :active, -> { where(active: true) }
  scope :for_company, ->(id) { where(company_id: id) }
end

class Post < ActiveRecord::Base
  belongs_to :user

  scope :published, -> { where(published: true) }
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

        # Arel.sql can supply a plain Ruby value alongside query attributes.
        binds = payload.fetch(:binds).map { |bind| bind.respond_to?(:value_for_database) ? bind.value_for_database : bind }
        queries << Normalizer.query(payload.fetch(:sql), binds)
      end
      outcome = Normalizer.read(ActiveRecord::RecordNotFound) do |shape|
        records = NamedQueries.run(name)
        next records unless records.is_a?(Array)

        shape[:class] = records.first.class.name unless records.empty?
        if name == "partial_users"
          user = records.fetch(0)
          shape[:active_record] = user.is_a?(ActiveRecord::Base)
          shape[:reader_error] = Normalizer.error_class { user.first_name }
        end
        records.map(&:attributes)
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
