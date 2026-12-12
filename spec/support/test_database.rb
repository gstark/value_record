# frozen_string_literal: true

require "pg"

module TestSupport
  class UnsafeDatabaseError < StandardError
  end

  module TestDatabase
    extend self

    def ensure_database!(name = database_name)
      with_maintenance_connection(name) do |conn|
        exists = conn.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [name])
        conn.exec("CREATE DATABASE #{conn.quote_ident(name)}") if exists.ntuples.zero?
      end
    end

    def setup!(name = database_name)
      ensure_database!(name)
      with_connection(name) do |conn|
        conn.exec("SET client_min_messages TO warning")
        conn.exec(File.read(File.join(__dir__, "schema.sql")))
      end
    end

    def connect(name = database_name)
      conn = open_connection(name)
      return conn unless block_given?

      begin
        yield conn
      ensure
        conn.close unless conn.finished?
      end
    end

    alias_method :with_connection, :connect

    def reset!(connection = nil)
      return with_connection { |conn| reset!(conn) } unless connection

      validate_database_name!(connection.db)
      connection.exec("TRUNCATE TABLE posts, users, companies RESTART IDENTITY CASCADE")
    end

    def drop!(name = database_name)
      with_maintenance_connection(name) do |conn|
        conn.exec("DROP DATABASE IF EXISTS #{conn.quote_ident(name)} WITH (FORCE)")
      end
    end

    private

    def open_connection(name)
      validate_database_name!(name)
      conn = PG.connect(connection_options.merge(dbname: name))
      conn.exec("SET TIME ZONE 'UTC'")
      conn
    rescue PG::Error
      conn&.close
      raise
    end

    def with_maintenance_connection(name, &block)
      validate_database_name!(name)
      PG.connect(connection_options.merge(dbname: "postgres"), &block)
    end

    def validate_database_name!(name)
      # PostgreSQL truncates longer identifiers, which can remove the test suffix.
      return if name && name.bytesize <= 63 && /\A[a-z0-9_]+_test(?:_[a-z0-9_]+)?\z/i.match?(name)

      raise UnsafeDatabaseError, "A dedicated PostgreSQL test database is required"
    end

    def database_name
      connection_options[:dbname]
    end

    def connection_options
      url = ENV["VALUE_RECORD_TEST_DATABASE_URL"]
      return {dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")} unless url

      PG::Connection.conninfo_parse(url).each_with_object({}) do |option, options|
        options[option[:keyword].to_sym] = option[:val] if option[:val]
      end
    rescue PG::Error, ArgumentError
      raise UnsafeDatabaseError, "Invalid test database URL", cause: nil
    end
  end
end
