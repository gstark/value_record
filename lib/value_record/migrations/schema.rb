# frozen_string_literal: true

require "fileutils"
require "open3"
require "strscan"

module ValueRecord
  module Migrations
    module MigrationTarget
      private

      # Config accepts libpq options such as sslmode only in a URL. A plus
      # sign in a PostgreSQL URL is literal, so spaces must use percent encoding.
      def config_from_params(params, **options)
        direct = params.slice(:host, :port, :dbname, :user, :password, :connect_timeout, :application_name)
        query = URI.encode_www_form(params.except(*direct.keys)).gsub("+", "%20")
        Config.new(url: "postgresql:///?#{query}", pool_size: 1, connect_timeout: nil, application_name: nil, **direct, **options)
      end

      def with_adapter(target)
        return yield target if target.is_a?(Adapter)

        config = case target
        when Config
          config_from_params(target.to_pg_params, checkout_timeout: target.checkout_timeout,
            prepared_statements: target.prepared_statements?, prepared_statement_limit: target.prepared_statement_limit)
        when Hash then Config.new(**target, pool_size: 1)
        else Config.new(url: target, pool_size: 1)
        end
        adapter = Adapter.from_config(config)
        yield adapter, config
      ensure
        adapter&.close
      end
    end
    private_constant :MigrationTarget

    module Schema
      extend MigrationTarget

      # A backslash at the start of a line can also be part of a function body.
      class DumpScanner < StringScanner
        def clean(normalize: false)
          result = string.dup.clear
          until eos?
            if bol?
              next if skip(/[ \t]*\\[^\n]*\n?/)
              next if normalize && skip_banner
            end
            next if normalize && result.end_with?("\n\n") && skip(/\n+/)

            start = pos
            advance
            result << string.byteslice(start...pos)
          end
          result
        end

        private

        def skip_banner
          skip(/--\n-- PostgreSQL database dump(?: complete)?\n--(?:\n|\z)/) ||
            skip(/-- Dumped (?:from database|by pg_dump) version[^\n]*\n?/)
        end

        def advance
          if skip(%r{/\*})
            depth = 1
            while depth.positive? && skip_until(%r{/\*|\*/})
              depth += (matched == "/*") ? 1 : -1
            end
            terminate if depth.positive?
          elsif (tag = scan(/\$(?:[[:alpha:]_][[:word:]]*)?\$/))
            skip_until(Regexp.new(Regexp.escape(tag))) || terminate
          else
            skip(/--[^\n]*|[eE]'(?:[^'\\]|\\.|'')*+'|'(?:[^']|'')*+'|"(?:[^"]|"")*+"|[[:alpha:]_][[:word:]$]*/m) || getch
          end
        end
      end
      private_constant :DumpScanner

      @dumpers = {}
      @mutex = Mutex.new

      class << self
        def register_dumper(name, &block)
          raise ArgumentError, "A dumper block is required" unless block

          key = name.to_sym
          @mutex.synchronize { @dumpers[key] = block }
          key
        end

        def unregister_dumper(name)
          key = name.to_sym
          @mutex.synchronize { @dumpers.delete(key) }
        end

        def registered_dumpers
          @mutex.synchronize { @dumpers.sort_by { |name, _| name.to_s }.to_h.freeze }
        end

        def clear_dumpers!
          @mutex.synchronize { @dumpers.clear }
          nil
        end

        def strip_psql_metacommands(sql)
          DumpScanner.new(sql).clean
        end

        def normalize_dump(sql)
          DumpScanner.new(sql.gsub("\r\n", "\n")).clean(normalize: true).strip + "\n"
        end

        def dump_table_rows(adapter, table_name, columns: nil, order_by: nil, schema: nil)
          table_rows(adapter, table_name, columns:, order_by:, schema:)
        end

        def load(target, path: nil, sql: nil, schema_caches: nil)
          raise ArgumentError, "Specify exactly one of path: or sql:" if path.nil? == sql.nil?

          cleaned = strip_psql_metacommands(sql || File.read(path, encoding: Encoding::UTF_8))
          with_adapter(target) do |adapter|
            adapter.with_connection do |connection|
              load_sql(connection, cleaned)
            rescue PG::Error => error
              raise SchemaLoadError, error.message
            ensure
              adapter.mark_search_path_dirty!(connection)
              adapter.default_schema_cache.clear!
              Array(schema_caches).each(&:clear!)
            end
          end
          true
        end

        def dump(target, path: nil, schemas: nil, extra_dumpers: nil, include_registered: true, pg_dump: "pg_dump")
          sql = with_adapter(target) do |adapter, config|
            params = config ? config.to_pg_params : adapter.with_connection(&:conninfo_hash)
            structure = normalize_dump(run_pg_dump(pg_dump, schemas, params))
            chunks = [structure, migration_versions(adapter)]
            dumpers = (include_registered ? registered_dumpers.values : []) + Array(extra_dumpers)
            dumpers.each { |dumper| chunks << dumper.call(adapter) }
            chunks.compact.map(&:strip).reject(&:empty?).join("\n\n") + "\n"
          end
          if path
            FileUtils.mkdir_p(File.dirname(path))
            File.write(path, sql, encoding: Encoding::UTF_8)
          end
          sql
        end

        private

        def table_rows(adapter, table_name, columns:, order_by:, schema:)
          adapter.with_connection do |connection|
            name = adapter.quote_ident(table_name)
            name = "#{adapter.quote_ident(schema)}.#{name}" if schema
            table = connection.exec_params(<<~SQL, [name], &:first)
              SELECT c.oid, n.nspname, c.relname FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = to_regclass($1)
            SQL
            next unless table

            columns ||= connection.exec_params(<<~SQL, [table.fetch("oid")]) { |result| result.column_values(0) }
              SELECT attname FROM pg_attribute
              WHERE attrelid = $1 AND attnum > 0 AND NOT attisdropped ORDER BY attnum ASC
            SQL
            relation = "#{adapter.quote_ident(table.fetch("nspname"))}.#{adapter.quote_ident(table.fetch("relname"))}"
            fields = Array(columns).map { |column| adapter.quote_ident(column) }.join(", ")
            order = Array(order_by || columns).map { |column| adapter.quote_ident(column) }.join(", ")
            rows = connection.exec("SELECT #{fields} FROM #{relation} ORDER BY #{order}") do |result|
              result.map_types!(PG::TypeMapAllStrings.new).values
            end
            next if rows.empty?

            rows = yield rows if block_given?

            values = rows.map do |row|
              literals = row.map { |value| value.nil? ? "NULL" : connection.escape_literal(value) }
              "  (#{literals.join(", ")})"
            end
            "INSERT INTO #{relation} (#{fields}) VALUES\n#{values.join(",\n")};".freeze
          end
        end

        def load_sql(connection, sql)
          previous = connection.exec("SELECT current_setting('search_path')") { |result| result.getvalue(0, 0) }
          result = connection.exec(sql) unless sql.strip.empty?
        ensure
          result&.clear
          if previous && !connection.finished? && connection.transaction_status == PG::PQTRANS_IDLE
            connection.exec_params("SELECT pg_catalog.set_config('search_path', $1, false)", [previous]).clear
          end
        end

        def run_pg_dump(command, schemas, params)
          env = {}
          %i[host port dbname user password sslmode passfile].each do |key|
            value = params[key].to_s
            env[(key == :dbname) ? "PGDATABASE" : "PG#{key.upcase}"] = value unless value.empty?
          end
          args = [command, "--schema-only", "--no-owner", "--no-privileges", "--encoding=UTF8"]
          Array(schemas).each { |schema| args.push("--schema", schema.to_s) }
          stdout, stderr, status = Open3.capture3(env, *args)
          raise SchemaDumpError, "#{command} failed (#{status}): #{stderr.strip}" unless status.success?

          stdout.force_encoding(Encoding::UTF_8)
        rescue Errno::ENOENT => error
          raise SchemaDumpError, "Cannot run #{command}: #{error.message}"
        end

        def migration_versions(adapter)
          table_rows(adapter, Migrator::SCHEMA_MIGRATIONS_TABLE, columns: :version, order_by: nil, schema: nil) do |rows|
            rows.map { |(version)| [MigrationFile.normalize_version(version)] }.uniq.sort_by { |(version)| version.to_i }
          end
        end
      end
    end
  end
end
