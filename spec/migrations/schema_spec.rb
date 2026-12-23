# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "support/test_database"
require "tmpdir"
require "value_record/migrations"

RSpec.describe ValueRecord::Migrations::Schema do
  def with_database
    name = "value_record_test_schema_#{SecureRandom.hex(6)}"
    TestSupport::TestDatabase.ensure_database!(name)
    options = {url: ENV["VALUE_RECORD_TEST_DATABASE_URL"], dbname: name, pool_size: 1}
    adapter = ValueRecord::Adapter.from_config(options)
    yield adapter, options
  ensure
    adapter&.close
    TestSupport::TestDatabase.drop!(name)
  end

  it "keeps a sorted, immutable snapshot of named dumpers" do
    expect { described_class.register_dumper(:missing) }.to raise_error(ArgumentError)
    expect(described_class.register_dumper("jobs") { "old" }).to eq(:jobs)
    described_class.register_dumper(:audit) { "audit" }
    replacement = -> { "new" }
    described_class.register_dumper(:jobs, &replacement)
    snapshot = described_class.registered_dumpers
    expect(snapshot).to be_frozen
    expect(snapshot.keys).to eq([:audit, :jobs])
    expect(described_class.unregister_dumper("jobs")).to equal(replacement)
    expect(described_class.unregister_dumper(:jobs)).to be_nil
    expect(snapshot.fetch(:jobs)).to equal(replacement)
    described_class.clear_dumpers!
    expect(described_class.registered_dumpers).to be_empty
  ensure
    described_class.clear_dumpers!
  end

  it "removes only top-level psql commands, including commands after quoted SQL" do
    sql = <<~'SQL'
      -- ignore ' $$ /* "
      SELECT 'a''
      \inside
      ', E'escaped\'
      \inside
      ', "a""
      \inside
      ", $$a
      \inside
      $$, $function$'$$'
      \inside
      $function$;
      /* nested /* comment */
      \inside
      */
      SELECT some$tag$ FROM things;
    SQL
    raw = "\\restrict abc\n#{sql}\\connect other\n\\unrestrict abc\n"
    expect(described_class.strip_psql_metacommands(raw)).to eq(sql)
  end

  it "normalizes pg_dump banners and spacing without changing multiline SQL values" do
    body = "SELECT $body$\n-- Dumped by pg_dump version 10\n\n\n\\keep\n$body$;"
    dump = <<~SQL
      --
      -- PostgreSQL database dump
      --

      \\restrict xyz
      -- Dumped from database version 15
      -- Dumped by pg_dump version 17
      SET client_encoding = 'UTF8';



      #{body}
      --
      -- PostgreSQL database dump complete
      --
      \\unrestrict xyz
    SQL
    expect(described_class.normalize_dump(dump.gsub("\n", "\r\n"))).to eq("SET client_encoding = 'UTF8';\n\n#{body}\n")
  end

  it "quotes resolved identifiers, orders by live columns and preserves SQL nulls" do
    with_database do |adapter|
      expect(described_class.dump_table_rows(adapter, "missing")).to be_nil
      adapter.with_connection do |connection|
        connection.exec(<<~SQL).clear
          CREATE SCHEMA "Jobs";
          CREATE TABLE "Jobs"."a""b" (v integer, old text, "Note" text);
          ALTER TABLE "Jobs"."a""b" DROP COLUMN old;
        SQL
        expect(described_class.dump_table_rows(adapter, 'a"b', schema: "Jobs")).to be_nil
        connection.exec(%(INSERT INTO "Jobs"."a""b" VALUES (10, NULL), (2, 'O''Reilly'), (2, 'Ada'))).clear
        connection.type_map_for_results = PG::BasicTypeMapForResults.new(connection)
      end
      sql = described_class.dump_table_rows(adapter, 'a"b', schema: "Jobs")
      expect(sql).to be_frozen
      expect(sql).to eq(<<~SQL.chomp)
        INSERT INTO "Jobs"."a""b" ("v", "Note") VALUES
          ('2', 'Ada'),
          ('2', 'O''Reilly'),
          ('10', NULL);
      SQL
      expect(described_class.dump_table_rows(adapter, 'a"b', schema: "Jobs", columns: :v, order_by: [:v]))
        .to eq(%(INSERT INTO "Jobs"."a""b" ("v") VALUES\n  ('2'),\n  ('2'),\n  ('10');))
    end
  end

  it "loads a raw file without PostgreSQL tools and restores the session and caches" do
    with_database do |adapter|
      adapter.execute("CREATE TABLE users (id integer PRIMARY KEY)")
      adapter.execute("SET search_path TO app, public")
      expect(adapter.search_path_key).to eq("{public}")
      caches = [adapter.default_schema_cache, ValueRecord::Schema::Cache.for_adapter(adapter)]
      caches.each { |cache| cache.fetch(:users) }
      Dir.mktmpdir do |directory|
        path = File.join(directory, "raw.sql")
        File.write(path, <<~'SQL')
          \restrict key
          SELECT pg_catalog.set_config('search_path', '', false);
          CREATE SCHEMA app;
          ALTER TABLE public.users ADD COLUMN email text;
          \unrestrict key
        SQL
        without_tools do
          expect(described_class.load(adapter, path:, schema_caches: caches.last)).to be(true)
        end
      end
      expect(adapter.execute("SHOW search_path").rows).to eq([["app, public"]])
      expect(adapter.search_path_key).to eq("{app,public}")
      caches.each { |cache| expect(cache.cached?(:users)).to be(false) }
      expect(adapter.execute("SELECT email FROM users").rows).to be_empty
    end
  end

  def without_tools
    previous = ENV["PATH"]
    ENV["PATH"] = ""
    yield
  ensure
    ENV["PATH"] = previous
  end

  it "requires exactly one source before opening a connection" do
    expect { described_class.load({}) }.to raise_error(ArgumentError)
    expect { described_class.load({}, path: "file.sql", sql: "") }.to raise_error(ArgumentError)
  end

  it "reports failed SQL and clears cached metadata after an error" do
    with_database do |adapter|
      adapter.execute("CREATE TABLE users (id integer PRIMARY KEY)")
      cache = adapter.default_schema_cache
      cache.fetch(:users)
      expect { described_class.load(adapter, sql: "SELECT broken") }
        .to raise_error(ValueRecord::Migrations::SchemaLoadError, /broken/)
      expect(cache.cached?(:users)).to be(false)
      expect(described_class.load(adapter, sql: " ")).to be(true)
    end
  end

  it "loads through temporary adapters for a hash, Config or URL" do
    with_database do |adapter, options|
      expect(described_class.load(options, sql: "CREATE TABLE log (v text)")).to be(true)
      config = ValueRecord::Config.new(**options)
      described_class.load(config, sql: "INSERT INTO log VALUES ('from config')")
      unless options[:url]
        described_class.load("postgresql:///#{options[:dbname]}", sql: "INSERT INTO log VALUES ('from url')")
      end
      expect(adapter.execute("SELECT v FROM log ORDER BY v").rows.flatten)
        .to eq(options[:url] ? ["from config"] : ["from config", "from url"])
    end
  end

  it "reports missing and failed pg_dump commands" do
    with_database do |adapter|
      expect { described_class.dump(adapter, pg_dump: "missing_value_record_pg_dump") }
        .to raise_error(ValueRecord::Migrations::SchemaDumpError, /missing_value_record_pg_dump/)
      expect { described_class.dump(adapter, schemas: ["unknown_schema"]) }
        .to raise_error(ValueRecord::Migrations::SchemaDumpError, /pg_dump/)
    end
  end

  it "round-trips a PostgreSQL schema and normalized numeric versions byte for byte" do
    with_database do |source, options|
      source.with_connection do |connection|
        connection.exec(<<~'SQL').clear
          CREATE TABLE authors (
            tenant uuid NOT NULL, id uuid DEFAULT gen_random_uuid(),
            PRIMARY KEY (tenant, id)
          );
          CREATE TABLE posts (
            id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
            tenant uuid NOT NULL, author uuid NOT NULL,
            title text CHECK (length(title) > 0), tags text[] DEFAULT '{}',
            UNIQUE (tenant, title) DEFERRABLE INITIALLY DEFERRED,
            FOREIGN KEY (tenant, author) REFERENCES authors (tenant, id)
              ON DELETE CASCADE ON UPDATE RESTRICT
          );
          CREATE INDEX posts_title ON posts USING btree (title);
          CREATE INDEX posts_tags ON posts USING gin (tags);
          CREATE FUNCTION example() RETURNS text LANGUAGE plpgsql AS $$
          BEGIN
            RETURN 'café
          \literal';
          END;
          $$;
          CREATE TABLE schema_migrations (version varchar PRIMARY KEY);
          INSERT INTO schema_migrations VALUES ('10'), ('009'), ('9'), ('100');
        SQL
      end
      Dir.mktmpdir do |directory|
        path = File.join(directory, "db", "structure.sql")
        sql = described_class.dump(options, path:)
        expect(File.read(path, encoding: "UTF-8")).to eq(sql)
        expect(sql).not_to match(/^\\(?:un)?restrict|^-- Dumped (?:by|from)|OWNER TO|^-- PostgreSQL database dump/)
        expect(sql).to include("USING gin", "USING btree", "DEFERRABLE INITIALLY DEFERRED", "ON UPDATE RESTRICT", "ON DELETE CASCADE")
        expect(sql).to end_with(<<~SQL)
          INSERT INTO "public"."schema_migrations" ("version") VALUES
            ('9'),
            ('10'),
            ('100');
        SQL
        with_database do |destination|
          without_tools { expect(described_class.load(destination, path:)).to be(true) }
          expect(destination.execute("SELECT example()").rows).to eq([["café\n\\literal"]])
          expect(destination.execute("SELECT version FROM schema_migrations ORDER BY version::int").rows.flatten).to eq(%w[9 10 100])
          copy = File.join(directory, "copy.sql")
          described_class.dump(destination, path: copy)
          expect(File.binread(copy)).to eq(File.binread(path))
        end
      end
    end
  end

  it "round-trips extension versions through a registered library dumper" do
    described_class.register_dumper(:decent_job) do |adapter|
      described_class.dump_table_rows(adapter, "decent_job_schema_migrations", order_by: "version")
    end
    with_database do |source, options|
      source.execute("CREATE TABLE decent_job_schema_migrations (version integer PRIMARY KEY)")
      source.execute("INSERT INTO decent_job_schema_migrations VALUES (11), (2)")
      sql = described_class.dump(ValueRecord::Config.new(**options))
      with_database do |destination|
        described_class.load(destination, sql:)
        expect(destination.execute("SELECT version FROM decent_job_schema_migrations ORDER BY version").rows).to eq([[2], [11]])
        expect(described_class.dump(destination)).to eq(sql)
      end
    end
  ensure
    described_class.unregister_dumper(:decent_job)
  end

  it "can skip registered dumpers and append nonblank extra SQL in order" do
    described_class.register_dumper(:library) { raise "must not run" }
    with_database do |adapter|
      extras = [->(db) { described_class.dump_table_rows(db, "missing") }, ->(_) { "  SELECT 1; " },
        ->(_) { "\n" }, ->(db) { "SELECT #{db.quote_ident("id")} FROM public.users;\n" }]
      sql = described_class.dump(adapter, include_registered: false, extra_dumpers: extras)
      expect(sql).to end_with(%(\n\nSELECT 1;\n\nSELECT "id" FROM public.users;\n))
    end
  ensure
    described_class.unregister_dumper(:library)
  end

  it "preserves libpq defaults and closes a temporary adapter when a dumper raises" do
    previous = ENV["PGAPPNAME"]
    ENV["PGAPPNAME"] = "migration_test"
    with_database do |_source, options|
      config = ValueRecord::Config.new(**options, pool_size: 3, application_name: nil)
      temporary = nil
      dumper = ->(adapter) {
        temporary = adapter
        expect(adapter.execute("SHOW application_name").rows).to eq([["migration_test"]])
        raise "stop dump"
      }
      expect { described_class.dump(config, extra_dumpers: dumper) }.to raise_error("stop dump")
      expect(temporary.closed?).to be(true)
      expect(config.pool_size).to eq(3)
    end
  ensure
    ENV["PGAPPNAME"] = previous
  end
end
