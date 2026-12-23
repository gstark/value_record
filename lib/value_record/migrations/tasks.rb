# frozen_string_literal: true

require "rake"
require "value_record/migrations"

module ValueRecord
  module Migrations
    module Tasks
      extend MigrationTarget

      class << self
        def install(config:, migrations_path: "db/migrate", schema_path: "db/structure.sql", namespace: :db,
          encoding: "UTF8", collation: nil, lc_collate: nil, lc_ctype: nil, baseline_version: nil,
          dump_schema: false, output: $stdout, application: Rake.application)
          resolve = -> { config.respond_to?(:call) ? config.call : config }
          migration_task = ->(name, dump: false, &action) {
            application.define_task(Rake::Task, name) do
              with_adapter(resolve.call) do |adapter|
                migrator = Migrator.new(adapter, paths: migrations_path, baseline_version:, output:)
                action.call(migrator)
                Schema.dump(adapter, path: schema_path) if dump && schema_path
              end
            end
          }

          application.in_namespace(namespace) do
            application.define_task(Rake::Task, :create) do
              Database.create(database_config(resolve.call), encoding:, collation:, lc_collate:, lc_ctype:, if_not_exists: true)
            end
            application.define_task(Rake::Task, :drop) do
              Database.drop(database_config(resolve.call), if_exists: true, force: ENV["FORCE"] == "1")
            end

            migration_task.call(:migrate, dump: dump_schema) { |migrator| migrator.migrate(target: env_version) }
            migration_task.call(:rollback, dump: dump_schema) do |migrator|
              migrator.rollback(steps: Integer(ENV.fetch("STEP", "1"), 10))
            end
            %i[up down].each do |direction|
              migration_task.call("migrate:#{direction}") do |migrator|
                version = env_version || raise(ArgumentError, "VERSION is required")
                migrator.public_send(direction, version)
              end
            end
            migration_task.call("migrate:status") do |migrator|
              output.puts("Status   Version          Name")
              migrator.status.each do |entry|
                output.puts(format("%-8s %-16s %s", entry.status, entry.version, entry.name || "(no file)"))
              end
            end
            migration_task.call(:abort_if_pending_migrations) { |migrator| migrator.check_pending! }

            %i[dump load].each do |operation|
              application.define_task(Rake::Task, "schema:#{operation}") do
                raise ArgumentError, "schema_path is required" unless schema_path

                with_adapter(resolve.call) { |adapter| Schema.public_send(operation, adapter, path: schema_path) }
              end
            end

            application.define_task(Rake::Task, :migration, [:name]) do |_, args|
              name = args[:name] || ENV["NAME"]
              raise ArgumentError, "Give a migration name or set NAME" if name.to_s.strip.empty?

              output.puts(Generator.generate(name, path: Array(migrations_path).first))
            end
          end
        end

        private

        def env_version
          version = ENV["VERSION"].to_s.strip
          version unless version.empty?
        end

        def database_config(target)
          return target unless target.is_a?(Adapter)

          params = target.with_connection(&:conninfo_hash).reject { |_, value| value.to_s.empty? }
          timeout = params[:connect_timeout].to_i
          config_from_params(params, connect_timeout: (timeout if timeout.positive?))
        end
      end
    end
  end
end
