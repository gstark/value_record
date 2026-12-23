# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "stringio"
require "support/test_database"
require "tmpdir"
require "value_record/migrations"

RSpec.describe ValueRecord::Migrations::Migrator do
  def in_sandbox
    name = "value_record_test_migrator_#{SecureRandom.hex(6)}"
    TestSupport::TestDatabase.ensure_database!(name)
    Dir.mktmpdir("value_record_migrations") do |directory|
      adapter = open_adapter(name)
      yield adapter, directory
    ensure
      adapter&.close
    end
  ensure
    TestSupport::TestDatabase.drop!(name)
  end

  def open_adapter(name)
    connector = ->(_config) { TestSupport::TestDatabase.connect(name) }
    ValueRecord::Adapter.from_config(ValueRecord::Config.new(dbname: name, pool_size: 1), connector:)
  end

  def database_of(adapter)
    adapter.execute("SELECT current_database()").rows.dig(0, 0)
  end

  def write_migration(directory, basename, body)
    class_name = basename.sub(/\A\d+_/, "").split("_").map(&:capitalize).join
    path = File.join(directory, "#{basename}.rb")
    File.write(path, <<~RUBY)
      # frozen_string_literal: true

      class #{class_name} < ValueRecord::Migrations::Migration
      #{body.gsub(/^(?=.)/, "  ")}
      end
    RUBY
    path
  end

  def write_table_migration(directory, version, table)
    write_migration(directory, "#{version}_create_#{table}", <<~RUBY)
      def up = execute("CREATE TABLE #{table} (id bigserial PRIMARY KEY)")

      def down = execute("DROP TABLE #{table}")
    RUBY
  end

  def record_versions(adapter, *versions)
    adapter.execute("CREATE TABLE schema_migrations (version character varying NOT NULL PRIMARY KEY)")
    versions.each { |version| adapter.execute("INSERT INTO schema_migrations (version) VALUES ($1)", [version]) }
  end

  def stored_versions(adapter)
    adapter.execute("SELECT version FROM schema_migrations ORDER BY version").rows.flatten
  end

  def table?(adapter, name)
    adapter.execute("SELECT to_regclass($1) IS NOT NULL", [name]).rows.dig(0, 0)
  end

  def advisory_locks(adapter)
    adapter.execute(<<~SQL).rows.dig(0, 0)
      SELECT count(*) FROM pg_locks
      WHERE locktype = 'advisory' AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
    SQL
  end

  def versions(files)
    files.map(&:version)
  end

  describe "#migrate" do
    it "runs pending migrations in numeric version order, each in its own transaction" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE log (id serial, label text, txid bigint)")
        {"10_third" => "third", "9_second" => "second", "002_first" => "first"}.each do |basename, label|
          write_migration(directory, basename, <<~RUBY)
            def up = execute("INSERT INTO log (label, txid) VALUES ('#{label}', txid_current())")
          RUBY
        end
        File.write(File.join(directory, ".keep"), "")

        migrator = described_class.new(adapter, paths: directory)
        expect(versions(migrator.migrate)).to eq(%w[2 9 10])

        rows = adapter.execute("SELECT label, txid FROM log ORDER BY id").rows
        expect(rows.map(&:first)).to eq(%w[first second third])
        expect(rows.map(&:last).uniq.size).to eq(3)
        expect(stored_versions(adapter)).to match_array(%w[2 9 10])
        expect(migrator.migrate).to eq([])
        expect(advisory_locks(adapter)).to eq(0)
      end
    end

    it "leaves no trace of a failed migration and keeps the earlier ones" do
      in_sandbox do |adapter, directory|
        write_table_migration(directory, 1, "users")
        write_migration(directory, "2_break_things", <<~RUBY)
          def up
            execute("CREATE TABLE posts (id int); INSERT INTO users DEFAULT VALUES")
            execute("SELECT missing_column FROM users")
          end
        RUBY
        write_table_migration(directory, 3, "companies")

        expect { described_class.new(adapter, paths: directory).migrate }
          .to raise_error(ValueRecord::StatementError, /missing_column/) { |error| expect(error.sqlstate).to eq("42703") }

        expect(stored_versions(adapter)).to eq(%w[1])
        expect(%w[users posts companies].select { |name| table?(adapter, name) }).to eq(%w[users])
        expect(adapter.execute("SELECT count(*) FROM users").rows).to eq([[0]])
        expect(advisory_locks(adapter)).to eq(0)
      end
    end

    it "does not record a migration that rolls itself back" do
      in_sandbox do |adapter, directory|
        write_migration(directory, "1_change_mind", <<~RUBY)
          def up
            execute("CREATE TABLE users (id int)")
            raise ValueRecord::Rollback
          end
        RUBY

        expect { described_class.new(adapter, paths: directory).migrate }
          .to raise_error(ValueRecord::Migrations::Error, /1_change_mind.*rolled back/)
        expect(stored_versions(adapter)).to be_empty
        expect(table?(adapter, "users")).to be(false)
      end
    end

    it "loads every pending migration before it runs the first one" do
      in_sandbox do |adapter, directory|
        write_table_migration(directory, 1, "users")
        File.write(File.join(directory, "2_wrong_class.rb"), "class SomethingElse; end\n")

        expect { described_class.new(adapter, paths: directory).migrate }
          .to raise_error(ValueRecord::Migrations::Error, /2_wrong_class\.rb to define WrongClass/)
        expect(table?(adapter, "users")).to be(false)
      end
    end
  end

  describe "disable_ddl_transaction!" do
    def write_concurrent_index(directory, version = 2)
      write_migration(directory, "#{version}_index_users", <<~RUBY)
        disable_ddl_transaction!

        def up = execute("CREATE INDEX CONCURRENTLY index_users_on_id ON users (id)")

        def down = execute("DROP INDEX CONCURRENTLY index_users_on_id")
      RUBY
    end

    it "runs CREATE INDEX CONCURRENTLY and its reversal" do
      in_sandbox do |adapter, directory|
        write_table_migration(directory, 1, "users")
        write_concurrent_index(directory)
        migrator = described_class.new(adapter, paths: directory)

        expect(versions(migrator.migrate)).to eq(%w[1 2])
        expect(adapter.execute("SELECT indisvalid FROM pg_index WHERE indexrelid = 'index_users_on_id'::regclass").rows)
          .to eq([[true]])
        expect(stored_versions(adapter)).to eq(%w[1 2])

        migrator.rollback
        expect(table?(adapter, "index_users_on_id")).to be(false)
        expect(stored_versions(adapter)).to eq(%w[1])
      end
    end

    it "refuses to run inside an open transaction" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE users (id int)")
        write_concurrent_index(directory)
        migrator = described_class.new(adapter, paths: directory)
        message = "Cannot run a migration with disable_ddl_transaction! inside an open transaction"

        adapter.transaction do
          expect { migrator.migrate }.to raise_error(ValueRecord::Migrations::Error, message)
        end
        adapter.with_connection do |connection|
          borrowed = ValueRecord::Adapter.from_connection(connection)
          connection.exec("BEGIN")
          expect { described_class.new(borrowed, paths: directory).migrate }
            .to raise_error(ValueRecord::Migrations::Error, message)
          connection.exec("ROLLBACK")
        end
        expect(migrator.recorded_versions).to be_empty
        expect(advisory_locks(adapter)).to eq(0)
      end
    end

    it "does not record a failed migration, and cleans up a transaction that it left open" do
      in_sandbox do |adapter, directory|
        path = write_migration(directory, "1_leave_open", <<~RUBY)
          disable_ddl_transaction!

          def up = execute("BEGIN; CREATE TABLE users (id int)")
        RUBY
        migrator = described_class.new(adapter, paths: directory)
        expect { migrator.migrate }.to raise_error(ValueRecord::Migrations::Error, /left a transaction open/)

        File.write(path, File.read(path).sub("(id int)", "(id missing_type)"))
        expect { migrator.migrate }.to raise_error(ValueRecord::StatementError, /missing_type/)

        expect(table?(adapter, "users")).to be(false)
        expect(stored_versions(adapter)).to be_empty
        expect(advisory_locks(adapter)).to eq(0)
      end
    end
  end

  describe "concurrent runs" do
    def migrate_twice(adapter, directory)
      name = database_of(adapter)
      gate = Queue.new
      threads = Array.new(2) do
        Thread.new do
          Thread.current.report_on_exception = false
          runner = open_adapter(name)
          gate.pop
          versions(described_class.new(runner, paths: directory).migrate)
        ensure
          runner&.close
        end
      end
      2.times { gate << true }
      threads.map(&:value)
    end

    it "runs each migration once while the second runner waits" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE runs (label text)")
        write_migration(directory, "1_slow_count", <<~RUBY)
          def up = execute("INSERT INTO runs VALUES ('one'); SELECT pg_sleep(0.4)")
        RUBY
        write_table_migration(directory, 2, "users")

        expect(migrate_twice(adapter, directory)).to contain_exactly(%w[1 2], [])
        expect(adapter.execute("SELECT count(*) FROM runs").rows).to eq([[1]])
        expect(stored_versions(adapter)).to eq(%w[1 2])
        expect(advisory_locks(adapter)).to eq(0)
      end
    end

    # A session that waits inside pg_advisory_lock holds a snapshot. CREATE INDEX
    # CONCURRENTLY waits for that snapshot, and PostgreSQL reports a deadlock.
    it "does not deadlock when the running migration builds an index concurrently" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE users (id int)")
        write_migration(directory, "1_index_users", <<~RUBY)
          disable_ddl_transaction!

          def up
            execute("SELECT pg_sleep(0.4)")
            execute("CREATE INDEX CONCURRENTLY index_users_on_id ON users (id)")
          end
        RUBY

        expect(migrate_twice(adapter, directory)).to contain_exactly(%w[1], [])
      end
    end
  end

  describe "an existing Active Record schema_migrations table" do
    it "recognizes recorded versions and appends new ones without conversion" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "20250101000000", "20250102000000")
        columns = <<~SQL
          SELECT column_name, data_type, is_nullable, character_maximum_length FROM information_schema.columns
          WHERE table_name = 'schema_migrations'
        SQL
        before = adapter.execute(columns).rows
        write_migration(directory, "20250101000000_already_applied", "def up = raise(\"must not run\")")
        write_table_migration(directory, 20250103000000, "users")

        migrator = described_class.new(adapter, paths: directory)
        expect(versions(migrator.migrate)).to eq(%w[20250103000000])
        expect(stored_versions(adapter)).to eq(%w[20250101000000 20250102000000 20250103000000])
        expect(adapter.execute(columns).rows).to eq(before)
      end
    end

    it "creates the same table that Active Record creates" do
      in_sandbox do |adapter, directory|
        described_class.new(adapter, paths: directory).migrate
        expect(adapter.execute(<<~SQL).rows).to eq([["version", "character varying", "NO", nil]])
          SELECT column_name, data_type, is_nullable, character_maximum_length FROM information_schema.columns
          WHERE table_name = 'schema_migrations'
        SQL
        expect(adapter.execute(<<~SQL).rows).to eq([["schema_migrations_pkey", "PRIMARY KEY (version)"]])
          SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'schema_migrations'::regclass AND contype = 'p'
        SQL
      end
    end

    it "uses a table that is later in the search path" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "1")
        adapter.execute("CREATE SCHEMA app")
        adapter.execute("SET search_path TO app, public")
        write_migration(directory, "1_already_applied", "def up = raise(\"must not run\")")

        expect(described_class.new(adapter, paths: directory).migrate).to be_empty
        expect(table?(adapter, "app.schema_migrations")).to be(false)
      end
    end
  end

  describe "targets, rollback and single versions" do
    def in_three_table_sandbox
      in_sandbox do |adapter, directory|
        %w[users posts comments].each.with_index(1) { |table, version| write_table_migration(directory, version, table) }
        yield described_class.new(adapter, paths: directory), adapter, directory
      end
    end

    it "migrates up and down to a target" do
      in_three_table_sandbox do |migrator, adapter|
        expect(versions(migrator.migrate(target: 2))).to eq(%w[1 2])
        expect(migrator.current_version).to eq("2")
        expect(versions(migrator.migrate(target: "003"))).to eq(%w[3])
        expect(versions(migrator.migrate(target: "1"))).to eq(%w[3 2])
        expect(%w[users posts comments].select { |name| table?(adapter, name) }).to eq(%w[users])
        expect(versions(migrator.migrate(target: 0))).to eq(%w[1])
        expect(migrator.current_version).to be_nil
      end
    end

    it "reverts later migrations before it fills a gap below the target" do
      in_three_table_sandbox do |migrator|
        migrator.up(1)
        migrator.up(3)
        expect(versions(migrator.migrate(target: 2))).to eq(%w[3 2])
        expect(migrator.recorded_versions).to eq(%w[1 2])
      end
    end

    it "rejects an unknown target, and accepts a recorded one that has no file" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "5")
        write_table_migration(directory, 6, "users")
        migrator = described_class.new(adapter, paths: directory)
        expect { migrator.migrate(target: 4) }.to raise_error(ValueRecord::Migrations::UnknownVersionError, /4/)
        migrator.migrate
        expect(versions(migrator.migrate(target: 5))).to eq(%w[6])
        expect(migrator.recorded_versions).to eq(%w[5])
      end
    end

    it "rolls back the latest versions" do
      in_three_table_sandbox do |migrator, adapter|
        migrator.migrate
        expect(versions(migrator.rollback)).to eq(%w[3])
        expect(versions(migrator.rollback(steps: 5))).to eq(%w[2 1])
        expect(migrator.rollback).to eq([])
        expect(table?(adapter, "users")).to be(false)
        [0, -1, "1", nil].each { |steps| expect { migrator.rollback(steps:) }.to raise_error(ArgumentError) }
      end
    end

    it "reverts nothing when a version in the range has no file" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "1")
        write_table_migration(directory, 2, "users")
        migrator = described_class.new(adapter, paths: directory)
        migrator.migrate

        [-> { migrator.rollback(steps: 2) }, -> { migrator.migrate(target: 0) }].each do |operation|
          expect(&operation).to raise_error(ValueRecord::Migrations::IrreversibleMigrationError, /1/)
        end
        expect(migrator.recorded_versions).to eq(%w[1 2])
        expect(table?(adapter, "users")).to be(true)
      end
    end

    it "keeps a migration recorded when it has no down method" do
      in_sandbox do |adapter, directory|
        write_migration(directory, "1_create_users", %(def up = execute("CREATE TABLE users (id int)")))
        migrator = described_class.new(adapter, paths: directory)
        migrator.migrate
        expect { migrator.rollback }
          .to raise_error(ValueRecord::Migrations::IrreversibleMigrationError, /CreateUsers does not implement #down/)
        expect(migrator.recorded_versions).to eq(%w[1])
      end
    end

    it "runs one version up or down, and does nothing when there is no work" do
      in_three_table_sandbox do |migrator|
        expect(migrator.up("2")).to have_attributes(version: "2", name: "create_posts")
        expect(migrator.up(2)).to be_nil
        expect(migrator.recorded_versions).to eq(%w[2])
        expect(migrator.down(1)).to be_nil
        expect(migrator.down(2)).to have_attributes(version: "2")
        expect(migrator.recorded_versions).to be_empty
        %i[up down].each do |direction|
          expect { migrator.public_send(direction, 9) }
            .to raise_error(ValueRecord::Migrations::UnknownVersionError, /9/)
        end
      end
    end
  end

  describe "read-only queries" do
    it "reports state without creating schema_migrations" do
      in_sandbox do |adapter, directory|
        write_table_migration(directory, 1, "users")
        migrator = described_class.new(adapter, paths: directory)

        expect(migrator.recorded_versions).to eq([]).and be_frozen
        expect(migrator.current_version).to be_nil
        expect(migrator.pending?).to be(true)
        expect(versions(migrator.pending_migrations)).to eq(%w[1])
        expect(migrator.pending_migrations).to be_frozen
        expect { migrator.check_pending! }
          .to raise_error(ValueRecord::Migrations::PendingMigrationError, /1_create_users/)
        expect(migrator.status.map(&:status)).to eq([:down])
        expect(table?(adapter, "schema_migrations")).to be(false)

        migrator.migrate
        expect(migrator.pending?).to be(false)
        expect(migrator.check_pending!).to be_nil
      end
    end

    it "orders recorded versions as numbers" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "10", "9", "100")
        migrator = described_class.new(adapter, paths: directory)
        expect(migrator.recorded_versions).to eq(%w[9 10 100])
        expect(migrator.current_version).to eq("100")
      end
    end

    it "accepts recorded versions that have no file" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "2", "4")
        path = write_table_migration(directory, 3, "users")
        write_table_migration(directory, 5, "posts")
        migrator = described_class.new(adapter, paths: directory)
        migrator.up(3)

        expect(migrator.status.map(&:to_h)).to eq([
          {status: :up, version: "2", name: nil, path: nil},
          {status: :up, version: "3", name: "create_users", path:},
          {status: :up, version: "4", name: nil, path: nil},
          {status: :down, version: "5", name: "create_posts", path: path.sub("3_create_users", "5_create_posts")}
        ])
        expect(migrator.status).to be_frozen
        expect(versions(migrator.migrate)).to eq(%w[5])
        expect(migrator.pending?).to be(false)
        expect(migrator.check_pending!).to be_nil
      end
    end
  end

  describe "baselines" do
    it "refuses a database behind the configured baseline_version" do
      in_sandbox do |adapter, directory|
        write_table_migration(directory, 20, "users")
        migrator = described_class.new(adapter, paths: directory, baseline_version: "0010")

        expect { migrator.migrate }.to raise_error(ValueRecord::Migrations::BaselineError, /behind baseline 10/)
        adapter.execute("INSERT INTO schema_migrations VALUES ('9')")
        expect { migrator.migrate }.to raise_error(ValueRecord::Migrations::BaselineError)
        expect { migrator.up(20) }.to raise_error(ValueRecord::Migrations::BaselineError)
        expect(table?(adapter, "users")).to be(false)

        adapter.execute("INSERT INTO schema_migrations VALUES ('10')")
        expect(versions(migrator.migrate)).to eq(%w[20])
      end
    end

    it "reports a database behind the configured baseline_version as pending, also with no files" do
      in_sandbox do |adapter, directory|
        migrator = described_class.new(adapter, paths: directory, baseline_version: 10)

        expect { migrator.check_pending! }.to raise_error(ValueRecord::Migrations::BaselineError, /behind baseline 10/)
        expect(table?(adapter, "schema_migrations")).to be(false)

        record_versions(adapter, "10")
        expect(migrator.check_pending!).to be_nil
      end
    end

    it "runs a baseline! migration on an empty database and skips it when it is recorded" do
      in_sandbox do |adapter, directory|
        write_baseline(directory)
        write_table_migration(directory, 11, "posts")
        migrator = described_class.new(adapter, paths: directory)
        expect(versions(migrator.migrate)).to eq(%w[10 11])
        expect(migrator.migrate).to eq([])
      end
    end

    it "refuses a baseline! migration on a database that has only older versions" do
      in_sandbox do |adapter, directory|
        record_versions(adapter, "8")
        write_table_migration(directory, 9, "posts")
        write_baseline(directory)
        migrator = described_class.new(adapter, paths: directory)

        [-> { migrator.migrate }, -> { migrator.up(10) }].each do |operation|
          expect(&operation).to raise_error(ValueRecord::Migrations::BaselineError, /10/)
        end
        expect(migrator.recorded_versions).to eq(%w[8])
        expect(%w[users posts].any? { |name| table?(adapter, name) }).to be(false)
      end
    end

    def write_baseline(directory)
      write_migration(directory, "10_baseline", <<~RUBY)
        baseline!

        def up = execute("CREATE TABLE users (id int)")
      RUBY
    end
  end

  describe "the migration connection" do
    it "exposes the live PG::Connection inside the migration transaction" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE users (name text, txid bigint)")
        path = write_migration(directory, "1_seed_users", <<~RUBY)
          def up
            raise "Not a PG::Connection" unless connection.raw_connection.instance_of?(PG::Connection)

            connection.raw_connection.exec_params("INSERT INTO users VALUES ($1, txid_current())", ["Ada"])
            execute("INSERT INTO users VALUES ($1, txid_current())", ["Grace"])
            raise "stop"
          end
        RUBY
        migrator = described_class.new(adapter, paths: directory)
        expect { migrator.migrate }.to raise_error(RuntimeError, "stop")
        expect(adapter.execute("SELECT * FROM users").rows).to be_empty

        File.write(path, File.read(path).sub(/^ *raise "stop"\n/, ""))
        migrator.migrate
        rows = adapter.execute("SELECT name, txid FROM users").rows
        expect(rows.map(&:first)).to eq(%w[Ada Grace])
        expect(rows.map(&:last).uniq.size).to eq(1)
      end
    end

    it "quotes identifiers and literals" do
      in_sandbox do |adapter, directory|
        write_migration(directory, "1_quote_values", <<~'RUBY')
          def up
            execute("CREATE TABLE #{quote_ident('odd "name"')} (value text)")
            execute("INSERT INTO #{quote_ident('odd "name"')} VALUES (#{quote_literal("O'Reilly")}), (#{quote_literal(nil)}), (#{quote_literal(7)})")
          end
        RUBY
        described_class.new(adapter, paths: directory).migrate
        expect(adapter.execute('SELECT value FROM "odd ""name"""').rows).to eq([["O'Reilly"], [nil], ["7"]])
      end
    end

    it "tells the adapter about a changed search path" do
      in_sandbox do |adapter, _directory|
        adapter.with_connection do |raw_connection|
          connection = ValueRecord::Migrations::Connection.new(adapter, raw_connection)
          expect(connection.execute("CREATE SCHEMA app; SET search_path TO app, public")).to be_nil
          expect(adapter.search_path_key).to eq("{app,public}")
        end
      end
    end
  end

  describe "schema caches" do
    it "lets a loaded model see a new column in the same run and after it" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE users (id serial PRIMARY KEY, name text)")
        user = Class.new(ValueRecord::Record) { table_name :users }
        user.adapter = adapter
        custom_cache = ValueRecord::Schema::Cache.for_adapter(adapter)
        custom = Class.new(ValueRecord::Record) { table_name :users }
        custom.adapter = adapter
        custom.schema_cache = custom_cache
        stub_const("MigratorSpecUser", user)
        [user, custom].each { |model| model.create!(name: "Ada") }
        expect(custom_cache.cached?(:users)).to be(true)

        write_migration(directory, "1_add_email", %(def up = execute("ALTER TABLE users ADD COLUMN email text")))
        write_migration(directory, "2_seed_email", %(def up = MigratorSpecUser.create!(name: "Sam", email: "sam@example.com")))
        described_class.new(adapter, paths: directory, schema_caches: custom_cache).migrate

        expect(adapter.default_schema_cache.cached?(:users)).to be(false)
        expect(custom_cache.cached?(:users)).to be(false)
        [user, custom].each do |model|
          created = model.create!(name: "Grace", email: "grace@example.com")
          expect(model.find(created.id).email).to eq("grace@example.com")
        end
        expect(user.where(name: "Sam").first!.email).to eq("sam@example.com")
      end
    end

    it "clears the caches after a failed run" do
      in_sandbox do |adapter, directory|
        adapter.execute("CREATE TABLE users (id serial PRIMARY KEY)")
        cache = ValueRecord::Schema::Cache.for_adapter(adapter)
        cache.fetch(:users)
        write_migration(directory, "1_fail", "def up = raise(\"stop\")")
        expect { described_class.new(adapter, paths: directory, schema_caches: [cache]).migrate }.to raise_error("stop")
        expect(cache.cached?(:users)).to be(false)
      end
    end
  end

  it "writes progress only to the given output" do
    in_sandbox do |adapter, directory|
      write_table_migration(directory, 1, "users")
      progress = StringIO.new
      migrator = described_class.new(adapter, paths: directory, output: progress)
      migrator.migrate
      migrator.rollback
      expect(progress.string.lines).to match([/\Amigrated 1_create_users \(\d+\.\d+s\)\n\z/, /\Areverted 1_create_users \(/])
      expect { described_class.new(adapter, paths: directory).migrate }.not_to output.to_stdout
    end
  end

  describe ValueRecord::Migrations::MigrationFile do
    def in_directories
      Dir.mktmpdir { |first| Dir.mktmpdir { |second| yield first, second } }
    end

    it "reads several directories and ignores missing ones and other files" do
      in_directories do |first, second|
        write_table_migration(first, "0002", "users")
        write_table_migration(second, 1, "posts")
        %w[.keep notes.rb 3_Upper.rb 4_backup.rb.bak].each { |name| File.write(File.join(first, name), "") }

        files = described_class.load_all([Pathname(first), second, first, File.join(first, "missing")])
        expect(files).to be_frozen.and all(be_frozen)
        expect(files.map { |file| [file.version, file.name, file.class_name] }).to eq([
          %w[1 create_posts CreatePosts], %w[2 create_users CreateUsers]
        ])
        expect(described_class.load_all(File.join(first, "missing"))).to eq([])
      end
    end

    it "rejects duplicate versions and class names across directories" do
      in_directories do |first, second|
        write_table_migration(first, "01", "users")
        path = write_table_migration(second, 1, "posts")
        expect { described_class.load_all([first, second]) }
          .to raise_error(ValueRecord::Migrations::DuplicateVersionError, /01_create_users.*1_create_posts/)

        File.rename(path, File.join(second, "2_create_users.rb"))
        expect { described_class.load_all([first, second]) }
          .to raise_error(ValueRecord::Migrations::DuplicateClassNameError, /CreateUsers/)
      end
    end

    it "isolates each load and resolves constants as a top-level file does" do
      in_directories do |directory|
        stub_const("Config", Class.new)
        write_migration(directory, "1_isolated", <<~RUBY)
          Helper = Class.new
          APP_CONFIG = ::Config.equal?(Config)
          LOADED_FROM = [__FILE__, __dir__].freeze
        RUBY
        file = described_class.load_all(directory).first
        first, second = Array.new(2) { file.load_class }

        expect(first).not_to equal(second)
        expect(first::APP_CONFIG).to be(true)
        expect(first::LOADED_FROM).to eq([file.path, File.realpath(directory)])
        expect(Object.const_defined?(:Isolated)).to be(false)
      end
    end

    it "accepts an explicit top-level class and rejects a missing or unrelated one" do
      in_directories do |directory|
        stub_const("MigratorSpecTopLevel", Class.new(ValueRecord::Migrations::Migration))
        File.write(File.join(directory, "1_migrator_spec_top_level.rb"), "")
        File.write(File.join(directory, "2_unrelated.rb"), "class Unrelated; end")
        File.write(File.join(directory, "3_absent.rb"), "")
        File.write(File.join(directory, "4_2fa.rb"), "")

        allowed, *rejected = described_class.load_all(directory)
        expect(allowed.load_class).to equal(MigratorSpecTopLevel)
        rejected.each { |file| expect { file.load_class }.to raise_error(ValueRecord::Migrations::Error, /#{file.path}/) }
      end
    end
  end

  describe ValueRecord::Migrations::Migration do
    it "inherits class settings without changing the superclass" do
      parent = Class.new(described_class)
      child = Class.new(parent)
      expect([parent.ddl_transaction?, parent.baseline?]).to eq([true, false])
      child.disable_ddl_transaction!
      child.baseline!
      expect([child.ddl_transaction?, child.baseline?]).to eq([false, true])
      expect([Class.new(child).ddl_transaction?, Class.new(child).baseline?]).to eq([false, true])
      expect([parent.ddl_transaction?, parent.baseline?, described_class.ddl_transaction?]).to eq([true, false, true])
    end

    it "requires an up method" do
      expect { described_class.new(nil).up }.to raise_error(NotImplementedError, /must implement #up/)
    end
  end
end
