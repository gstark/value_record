# frozen_string_literal: true

require "digest"

module ValueRecord
  module Migrations
    class Migrator
      SCHEMA_MIGRATIONS_TABLE = "schema_migrations"
      DEFAULT_LOCK_ID = Digest::SHA256.digest("value_record:migrations")[0, 8].unpack1("q>")
      LOCK_POLL_INTERVAL = 0.1
      private_constant :LOCK_POLL_INTERVAL

      StatusEntry = Data.define(:status, :version, :name, :path)

      def initialize(adapter, paths:, schema_caches: nil, baseline_version: nil, lock_id: DEFAULT_LOCK_ID, output: nil)
        @adapter = adapter
        @paths = paths
        @schema_caches = [adapter.default_schema_cache, *Array(schema_caches)]
        @baseline_version = MigrationFile.normalize_version(baseline_version) unless baseline_version.nil?
        @lock_id = lock_id
        @output = output
      end

      def migrate(target: nil)
        target &&= MigrationFile.normalize_version(target)
        files = migration_files
        with_lock do |connection, recorded|
          known = target.nil? || target == "0" || recorded.include?(target) || files.any? { |file| file.version == target }
          raise UnknownVersionError, "Unknown migration version #{target}" unless known

          ups = files.reject { |file| recorded.include?(file.version) }
          downs = []
          if target
            ups = ups.select { |file| file.version.to_i <= target.to_i }
            downs = files_to_revert(files, recorded.reverse.select { |version| version.to_i > target.to_i })
          end
          verify_baseline_version(recorded) if target.nil? || ups.any?

          # Revert first, so that a gap below the target is filled on the schema of the target.
          steps = downs.map { |file| [file, :down, file.load_class] } + load_ups(ups, recorded)
          steps.each { |step| run(connection, *step) }.map(&:first)
        end
      end

      def rollback(steps: 1)
        raise ArgumentError, "steps must be a positive integer" unless steps.is_a?(Integer) && steps.positive?

        files = migration_files
        with_lock do |connection, recorded|
          files_to_revert(files, recorded.reverse.first(steps))
            .map { |file| [file, :down, file.load_class] }
            .each { |step| run(connection, *step) }
            .map(&:first)
        end
      end

      def up(version)
        file = find_file(version)
        with_lock do |connection, recorded|
          next if recorded.include?(file.version)

          verify_baseline_version(recorded)
          load_ups([file], recorded).each { |step| run(connection, *step) }
          file
        end
      end

      def down(version)
        file = find_file(version)
        with_lock do |connection, recorded|
          next unless recorded.include?(file.version)

          run(connection, file, :down, file.load_class)
          file
        end
      end

      def recorded_versions
        return [].freeze unless schema_migrations_table?

        query("SELECT \"version\" FROM #{table}").rows
          .map { |(version)| MigrationFile.normalize_version(version) }
          .sort_by(&:to_i).freeze
      end

      def current_version
        recorded_versions.last
      end

      def pending_migrations
        recorded = recorded_versions
        migration_files.reject { |file| recorded.include?(file.version) }.freeze
      end

      def pending?
        !pending_migrations.empty?
      end

      def check_pending!
        verify_baseline_version(recorded_versions)
        pending = pending_migrations
        return if pending.empty?

        raise PendingMigrationError, "Pending migrations: #{pending.map { |file| label(file) }.join(", ")}"
      end

      def status
        recorded = recorded_versions
        files = migration_files
        entries = files.map do |file|
          status = recorded.include?(file.version) ? :up : :down
          StatusEntry.new(status:, version: file.version, name: file.name, path: file.path)
        end
        (recorded - files.map(&:version)).each do |version|
          entries << StatusEntry.new(status: :up, version:, name: nil, path: nil)
        end
        entries.sort_by { |entry| entry.version.to_i }.freeze
      end

      private

      def migration_files
        MigrationFile.load_all(@paths)
      end

      def find_file(version)
        version = MigrationFile.normalize_version(version)
        migration_files.find { |file| file.version == version } ||
          raise(UnknownVersionError, "No migration file has version #{version}")
      end

      def files_to_revert(files, versions)
        by_version = files.to_h { |file| [file.version, file] }
        missing = versions.reject { |version| by_version.key?(version) }
        unless missing.empty?
          raise IrreversibleMigrationError, "Cannot revert versions that have no migration file: #{missing.join(", ")}"
        end

        by_version.values_at(*versions)
      end

      def verify_baseline_version(recorded)
        return if @baseline_version.nil? || recorded.include?(@baseline_version)

        raise BaselineError, "The database is behind baseline #{@baseline_version}. " \
          "Load the schema or apply the older migrations first"
      end

      # Loading every class first means that a broken file or an unreachable
      # baseline stops the run before it changes the database.
      def load_ups(files, recorded)
        files.map do |file|
          migration_class = file.load_class
          if migration_class.baseline? && recorded.any?
            raise BaselineError, "The database is behind baseline #{label(file)}. " \
              "It records older migrations but not this one"
          end

          [file, :up, migration_class]
        end
      end

      # The advisory lock belongs to the session, so one connection must serve the whole run.
      def with_lock
        @adapter.with_connection do |raw_connection|
          acquire_lock
          begin
            create_schema_migrations_table unless schema_migrations_table?
            yield Connection.new(@adapter, raw_connection), recorded_versions
          ensure
            clear_schema_caches
            release_lock(raw_connection)
          end
        end
      end

      # A session blocked in pg_advisory_lock holds a snapshot. CREATE INDEX
      # CONCURRENTLY in the running migration waits for that snapshot, which is a
      # deadlock. Polling holds no snapshot between attempts.
      def acquire_lock
        waiting = false
        until query("SELECT pg_try_advisory_lock($1)", [@lock_id]).rows.dig(0, 0)
          @output&.puts("waiting for another migration run") unless waiting
          waiting = true
          sleep(LOCK_POLL_INTERVAL)
        end
      end

      # PostgreSQL releases the lock itself when the session ends. An error here
      # must not hide the error of a migration.
      def release_lock(raw_connection)
        return if raw_connection.finished?

        raw_connection.exec_params("SELECT pg_advisory_unlock($1)", [@lock_id]).clear
      rescue PG::Error
        nil
      end

      def run(connection, file, direction, migration_class)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        migration = migration_class.new(connection)
        if migration_class.ddl_transaction?
          run_in_transaction(migration, file, direction)
        else
          run_without_transaction(migration, file, direction)
        end
        clear_schema_caches
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        @output&.puts(format("%s %s (%.4fs)", (direction == :up) ? "migrated" : "reverted", label(file), elapsed))
      end

      # Inside a transaction of the caller, requires_new gives a savepoint. A failed
      # migration then leaves a usable session, which release_lock needs.
      def run_in_transaction(migration, file, direction)
        completed = @adapter.transaction(requires_new: true) do
          migration.public_send(direction)
          record(file, direction)
          true
        end
        # The adapter swallows ValueRecord::Rollback and returns nil.
        raise Error, "Migration #{label(file)} was rolled back" unless completed
      end

      def run_without_transaction(migration, file, direction)
        raw_connection = migration.raw_connection
        if @adapter.in_transaction? || open_transaction?(raw_connection)
          raise Error, "Cannot run a migration with disable_ddl_transaction! inside an open transaction"
        end

        begin
          migration.public_send(direction)
          raise Error, "Migration #{label(file)} left a transaction open" if open_transaction?(raw_connection)
        ensure
          raw_connection.exec("ROLLBACK").clear if open_transaction?(raw_connection)
        end
        record(file, direction)
      end

      def open_transaction?(raw_connection)
        !raw_connection.finished? &&
          [PG::PQTRANS_INTRANS, PG::PQTRANS_INERROR].include?(raw_connection.transaction_status)
      end

      def record(file, direction)
        if direction == :up
          query("INSERT INTO #{table} (\"version\") VALUES ($1)", [file.version])
        else
          query("DELETE FROM #{table} WHERE \"version\" = $1", [file.version])
        end
      end

      def schema_migrations_table?
        query("SELECT to_regclass($1) IS NOT NULL", [SCHEMA_MIGRATIONS_TABLE]).rows.dig(0, 0)
      end

      def create_schema_migrations_table
        query(<<~SQL)
          CREATE TABLE IF NOT EXISTS #{table} (
            "version" character varying NOT NULL PRIMARY KEY
          )
        SQL
      end

      def clear_schema_caches
        @schema_caches.each(&:clear!)
      end

      def query(sql, binds = [])
        @adapter.execute(sql, binds, schema: true)
      end

      def table
        @adapter.quote_ident(SCHEMA_MIGRATIONS_TABLE)
      end

      def label(file)
        "#{file.version}_#{file.name}"
      end
    end
  end
end
