# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "stringio"
require "support/test_database"
require "tmpdir"
require "value_record/migrations/tasks"

RSpec.describe ValueRecord::Migrations::Tasks do
  def with_database_name
    name = "value_record_test_tasks_#{SecureRandom.hex(6)}"
    options = {url: ENV["VALUE_RECORD_TEST_DATABASE_URL"], dbname: name}
    yield options
  ensure
    TestSupport::TestDatabase.drop!(name) if ValueRecord::Migrations::Database.exists?(options)
  end

  it "creates and drops the requested database lazily on an isolated application" do
    with_database_name do |options|
      calls = 0
      app = Rake::Application.new
      config = -> {
        calls += 1
        options
      }
      described_class.install(config:, encoding: "UTF8", collation: "en_US.UTF-8", application: app)
      expect(calls).to eq(0)
      expect(Rake.application.lookup("db:create")).to be_nil
      app["db:create"].invoke
      expect(calls).to eq(1)
      TestSupport::TestDatabase.connect(options.fetch(:dbname)) do |connection|
        expect(connection.exec(<<~SQL).values).to eq([["UTF8", "en_US.UTF-8", "en_US.UTF-8"]])
          SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = current_database()
        SQL
      end
      app["db:drop"].invoke
      expect(calls).to eq(2)
      expect(ValueRecord::Migrations::Database.exists?(options)).to be(false)
    end
  end

  def with_env(values)
    previous = ENV.to_hash.slice(*values.keys)
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    values.each_key { |key| ENV[key] = previous[key] }
  end

  def with_tasks(**settings)
    with_database_name do |options|
      TestSupport::TestDatabase.ensure_database!(options.fetch(:dbname))
      Dir.mktmpdir do |directory|
        %w[users posts].each.with_index(1) do |table, version|
          File.write(File.join(directory, "#{version}_create_#{table}.rb"), <<~RUBY)
            # frozen_string_literal: true

            class Create#{table.capitalize} < ValueRecord::Migrations::Migration
              def up = execute("CREATE TABLE #{table} (id integer PRIMARY KEY)")
              def down = execute("DROP TABLE #{table}")
            end
          RUBY
        end
        app = Rake::Application.new
        adapter = ValueRecord::Adapter.from_config(options)
        path = File.join(directory, "structure.sql")
        output = StringIO.new
        described_class.install(config: adapter, application: app, migrations_path: directory, schema_path: path, output:, **settings)
        with_env("VERSION" => nil, "STEP" => nil) { yield app, adapter, path, output }
      ensure
        adapter&.close
      end
    end
  end

  def versions(adapter)
    adapter.execute("SELECT version FROM schema_migrations ORDER BY version").rows.flatten
  end

  it "checks pending migrations and migrates without pg_dump by default" do
    with_tasks do |app, adapter, path|
      check = app["db:abort_if_pending_migrations"]
      expect { check.invoke }.to raise_error(ValueRecord::Migrations::PendingMigrationError)
      with_env("PATH" => "") { app["db:migrate"].invoke }
      expect(versions(adapter)).to eq(%w[1 2])
      expect(File.exist?(path)).to be(false)
      check.reenable
      check.invoke
    end
  end

  it "stops at VERSION and prints the status of applied, pending and missing files" do
    with_tasks(namespace: :store) do |app, adapter, _path, output|
      with_env("VERSION" => "1") { app["store:migrate"].invoke }
      expect(versions(adapter)).to eq(%w[1])
      adapter.execute("INSERT INTO schema_migrations VALUES ('0')")
      app["store:migrate:status"].invoke
      expect(output.string).to match(/Status   Version          Name\nup +0 +\(no file\)\nup +1 +create_users\ndown +2 +create_posts\n/)
    end
  end

  it "rolls back STEP versions and updates the schema after migrate and rollback when enabled" do
    with_tasks(dump_schema: true) do |app, adapter, path|
      app["db:migrate"].invoke
      expect(File.read(path)).to include("CREATE TABLE public.posts")
      with_env("STEP" => "2") { app["db:rollback"].invoke }
      expect(versions(adapter)).to be_empty
      expect(File.read(path)).not_to include("CREATE TABLE public.posts", "CREATE TABLE public.users")
    end
  end

  it "requires VERSION to run one migration up or down" do
    with_tasks do |app, adapter|
      %w[up down].each do |direction|
        task = app["db:migrate:#{direction}"]
        expect { task.invoke }.to raise_error(ArgumentError, /VERSION/)
        task.reenable
        with_env("VERSION" => "2") { task.invoke }
        expect(versions(adapter)).to eq((direction == "up") ? %w[2] : [])
      end
    end
  end

  it "dumps and loads explicitly and rejects a missing schema path" do
    with_tasks do |app, adapter, path|
      app["db:migrate"].invoke
      app["db:schema:dump"].invoke
      expect(File.read(path)).to include("CREATE TABLE public.users")
      adapter.execute("DROP TABLE posts, users, schema_migrations")
      with_env("PATH" => "") { app["db:schema:load"].invoke }
      expect(versions(adapter)).to eq(%w[1 2])
    end
    with_tasks(schema_path: nil, dump_schema: true) do |app|
      app["db:migrate"].invoke
      %w[load dump].each do |operation|
        expect { app["db:schema:#{operation}"].invoke }.to raise_error(ArgumentError, /schema_path/)
      end
    end
  end

  it "generates a migration from an argument or NAME without reading the database config" do
    Dir.mktmpdir do |directory|
      app = Rake::Application.new
      output = StringIO.new
      described_class.install(config: -> { raise "unexpected call" }, migrations_path: [directory], application: app, output:)
      task = app["db:migration"]
      with_env("NAME" => nil) { expect { task.invoke }.to raise_error(ArgumentError, /NAME/) }
      task.reenable
      with_env("NAME" => "AddTags") do
        task.invoke("CreateUsers")
        task.reenable
        task.invoke
      end
      paths = Dir.glob(File.join(directory, "*.rb"))
      expect(paths.map { |path| File.basename(path) }).to match([/create_users.rb$/, /add_tags.rb$/])
      expect(output.string.lines(chomp: true)).to eq(paths)
    end
  end

  it "uses the database of a caller-owned adapter for maintenance tasks" do
    with_tasks do |app, adapter|
      app["db:create"].invoke
      expect(adapter.closed?).to be(false)
      name = adapter.execute("SELECT current_database()").rows.dig(0, 0)
      with_env("FORCE" => "1") { app["db:drop"].invoke }
      expect(adapter.closed?).to be(false)
      options = {url: ENV["VALUE_RECORD_TEST_DATABASE_URL"], dbname: name}
      expect(ValueRecord::Migrations::Database.exists?(options)).to be(false)
    end
  end
end
