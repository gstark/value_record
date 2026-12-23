# frozen_string_literal: true

module ValueRecord
  module Migrations
    module Database
      class << self
        def create(config, encoding: "UTF8", collation: nil, lc_collate: nil, lc_ctype: nil, template: nil,
          owner: nil, if_not_exists: false, maintenance_db: "postgres")
          lc_collate ||= collation
          lc_ctype ||= collation
          # Only template0 accepts an encoding or locale that differs from its own.
          template ||= "template0" if encoding || lc_collate || lc_ctype

          with_maintenance_connection(config, maintenance_db) do |connection, dbname|
            next false if if_not_exists && database_exists?(connection, dbname)

            sql = ["CREATE DATABASE #{connection.quote_ident(dbname)}"]
            sql << "OWNER #{connection.quote_ident(owner.to_s)}" if owner
            sql << "TEMPLATE #{connection.quote_ident(template.to_s)}" if template
            sql << "ENCODING #{connection.escape_literal(encoding.to_s)}" if encoding
            sql << "LC_COLLATE #{connection.escape_literal(lc_collate.to_s)}" if lc_collate
            sql << "LC_CTYPE #{connection.escape_literal(lc_ctype.to_s)}" if lc_ctype
            connection.exec(sql.join(" "))
            true
          end
        end

        def drop(config, if_exists: true, force: false, maintenance_db: "postgres")
          with_maintenance_connection(config, maintenance_db) do |connection, dbname|
            sql = "DROP DATABASE #{"IF EXISTS " if if_exists}#{connection.quote_ident(dbname)}"
            sql += " WITH (FORCE)" if force
            connection.exec(sql)
            true
          end
        end

        def exists?(config, maintenance_db: "postgres")
          with_maintenance_connection(config, maintenance_db) do |connection, dbname|
            database_exists?(connection, dbname)
          end
        end

        private

        def with_maintenance_connection(config, maintenance_db)
          params = normalize_config(config).to_pg_params
          dbname = params[:dbname].to_s
          raise ConfigurationError, "Specify a database name" if dbname.strip.empty?

          require "pg"
          begin
            connection = PG.connect(params.merge(dbname: maintenance_db))
            # DROP DATABASE IF EXISTS prints a notice to stderr for a missing database.
            connection.exec("SET client_min_messages TO warning")
            yield connection, dbname
          rescue PG::Error => error
            raise DatabaseError, error.message
          ensure
            connection&.close
          end
        end

        def normalize_config(config)
          case config
          when Config then config
          when Hash then Config.new(**config)
          else Config.new(url: config)
          end
        end

        def database_exists?(connection, dbname)
          connection.exec_params("SELECT 1 FROM pg_database WHERE datname = $1", [dbname]).ntuples.positive?
        end
      end
    end
  end
end
