# frozen_string_literal: true

module ValueRecord
  module Schema
    module TableName
      private

      def resolve_name(table_name, schema)
        name = table_name.to_s
        schema, name = name.split(".", 2) if schema.nil? && name.include?(".")
        schema = schema.nil? ? @default_schema : -schema.to_s
        if name.empty? || name.include?(".") || schema == ""
          raise ArgumentError, "Expected a table name or schema.table"
        end
        [schema, name]
      end
    end
    private_constant :TableName

    class Introspector
      include TableName

      RELATION_KINDS = {
        "r" => :table, "p" => :partitioned_table, "v" => :view,
        "m" => :materialized_view, "f" => :foreign_table
      }.freeze

      IDENTITY_KINDS = {"a" => :always, "d" => :by_default}.freeze
      GENERATED_KINDS = {"s" => :stored, "v" => :virtual}.freeze

      # Keep the relation, columns and constraint in a single PostgreSQL snapshot.
      CATALOG_SQL = <<~SQL
        SELECT n.nspname, c.relname, c.relkind, c.oid::bigint AS table_oid, a.attname, a.attnum,
               COALESCE(base_t.oid, a.atttypid)::bigint AS oid,
               COALESCE(
                 NULLIF(a.atttypmod, -1),
                 NULLIF(base_t.domain_typmod, -1),
                 NULLIF(elem_t.domain_typmod, -1),
                 -1
               ) AS atttypmod,
               GREATEST(a.attndims, COALESCE(base_t.domain_ndims, 0)) AS attndims,
               COALESCE(elem_arr.typname, base_t.typname, t.typname) AS typname,
               pg_catalog.format_type(a.atttypid, a.atttypmod) AS sql_type,
               pg_catalog.format_type(a.atttypid, -1) AS base_sql_type,
               NOT a.attnotnull AS nullable, a.attidentity, a.attgenerated,
               pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS expression,
               pk.ordinality AS key_position,
               (
                 -- A classic INHERITS parent reads its children's rows too, and its
                 -- indexes do not cover them. Partitioned tables (relkind 'p') do
                 -- enforce their unique indexes across partitions.
                 NOT (
                   c.relkind = 'r'
                   AND EXISTS (
                     SELECT 1
                     FROM pg_catalog.pg_inherits inh
                     WHERE inh.inhparent = c.oid
                   )
                 )
                 AND EXISTS (
                   SELECT 1
                   FROM pg_catalog.pg_index idx
                   WHERE idx.indrelid = c.oid
                     AND idx.indisunique
                     AND idx.indimmediate
                     AND idx.indisvalid
                     AND idx.indisready
                     AND idx.indpred IS NULL
                     AND idx.indexprs IS NULL
                     AND idx.indnkeyatts = 1
                     AND idx.indkey[0] = a.attnum
                     AND (idx.indcollation[0] = 0 OR idx.indcollation[0] = a.attcollation)
                     AND EXISTS (
                       SELECT 1
                       FROM pg_catalog.pg_opclass opc
                       WHERE opc.oid = idx.indclass[0] AND opc.opcdefault
                     )
                 )
               ) AS is_unique
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_catalog.pg_attribute a
          ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
        LEFT JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
        LEFT JOIN LATERAL (
          WITH RECURSIVE domain_chain AS (
            SELECT t.oid, t.typname, t.typbasetype, t.typelem,
                   t.typtypmod AS domain_typmod, t.typndims AS domain_ndims
            WHERE t.oid IS NOT NULL
            UNION ALL
            SELECT pt.oid, pt.typname, pt.typbasetype, pt.typelem,
                   CASE WHEN domain_chain.domain_typmod <> -1 THEN domain_chain.domain_typmod ELSE pt.typtypmod END,
                   CASE WHEN domain_chain.domain_ndims > 0 THEN domain_chain.domain_ndims ELSE pt.typndims END
            FROM domain_chain
            JOIN pg_catalog.pg_type pt ON pt.oid = domain_chain.typbasetype
            WHERE domain_chain.typbasetype <> 0
          )
          SELECT oid, typname, typelem, domain_typmod, domain_ndims
          FROM domain_chain
          WHERE typbasetype = 0
          LIMIT 1
        ) base_t ON TRUE
        LEFT JOIN pg_catalog.pg_type raw_elem
          ON base_t.typelem <> 0 AND raw_elem.oid = base_t.typelem
          AND raw_elem.typtype = 'd' AND raw_elem.typarray = base_t.oid
        LEFT JOIN LATERAL (
          WITH RECURSIVE elem_chain AS (
            SELECT raw_elem.oid, raw_elem.typbasetype, raw_elem.typarray,
                   raw_elem.typtypmod AS domain_typmod
            WHERE raw_elem.oid IS NOT NULL
            UNION ALL
            SELECT pt.oid, pt.typbasetype, pt.typarray,
                   CASE WHEN elem_chain.domain_typmod <> -1 THEN elem_chain.domain_typmod ELSE pt.typtypmod END
            FROM elem_chain
            JOIN pg_catalog.pg_type pt ON pt.oid = elem_chain.typbasetype
            WHERE elem_chain.typbasetype <> 0
          )
          SELECT typarray, domain_typmod
          FROM elem_chain
          WHERE typbasetype = 0
          LIMIT 1
        ) elem_t ON TRUE
        LEFT JOIN pg_catalog.pg_type elem_arr
          ON elem_t.typarray <> 0 AND elem_arr.oid = elem_t.typarray
        LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = c.oid AND d.adnum = a.attnum
        LEFT JOIN pg_catalog.pg_constraint k ON k.conrelid = c.oid AND k.contype = 'p'
        LEFT JOIN pg_catalog.unnest(k.conkey) WITH ORDINALITY AS pk(attnum, ordinality) ON pk.attnum = a.attnum
        WHERE CASE WHEN $1::text IS NULL THEN pg_catalog.pg_table_is_visible(c.oid)
                   ELSE n.nspname = $1::text END
          AND c.relname = $2::text AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
        ORDER BY a.attnum
      SQL
      private_constant :RELATION_KINDS, :IDENTITY_KINDS, :GENERATED_KINDS, :CATALOG_SQL

      def initialize(adapter, default_schema: nil)
        @adapter = adapter
        @default_schema = -default_schema.to_s unless default_schema.nil?
      end

      def search_path_key
        @adapter.search_path_key if @adapter.respond_to?(:search_path_key)
      end

      def connection_held?
        @adapter.respond_to?(:connection_held?) && @adapter.connection_held?
      end

      def inspect_table(table_name, schema: nil, primary_key: nil)
        schema, name = resolve_name(table_name, schema)
        rows = @adapter.execute(CATALOG_SQL, [schema, name], category: :schema, schema: true).hashes
        raise TableNotFoundError, "Table #{[schema, name].compact.join(".").inspect} not found" if rows.empty?

        relation = rows.first
        relation_kind = RELATION_KINDS.fetch(relation["relkind"])
        primary_key = resolve_primary_key(rows, primary_key)
        columns = rows.filter_map { |row| build_column(row, primary_key, relation_kind) if row["attnum"] }
        TableMetadata.new(
          schema: relation["nspname"], name: relation["relname"],
          relation_kind:, columns:, primary_key:, oid: relation["table_oid"]
        )
      end

      private

      def resolve_primary_key(rows, override)
        table = "#{rows.first["nspname"]}.#{rows.first["relname"]}"
        case override
        when false
          return nil
        when nil
          keys = rows.select { |row| row["key_position"] }.sort_by { |row| row["key_position"] }
          names = keys.map { |row| row["attname"] }
          return names.first&.to_sym if names.size <= 1

          raise CompositePrimaryKeyError,
            "Composite primary keys are not supported for #{table.inspect} (#{names.join(", ")})"
        when String, Symbol
          return override.to_sym if rows.any? { |row| row["attname"] == override.to_s }
        end

        raise InvalidPrimaryKeyError, "Invalid primary key #{override.inspect} for #{table.inspect}"
      end

      def build_column(row, primary_key, relation_kind)
        name = row["attname"].to_sym
        identity = IDENTITY_KINDS[row["attidentity"]]
        attgenerated = row["attgenerated"]
        generated = GENERATED_KINDS.fetch(attgenerated, :generated) if attgenerated && !attgenerated.empty?
        expression = row["expression"]
        unique = (%i[view materialized_view].include?(relation_kind) ? nil : row["is_unique"] == true)
        ColumnMetadata.new(
          name:, position: row["attnum"], oid: row["oid"], sql_type: row["sql_type"],
          base_sql_type: row["base_sql_type"],
          type_name: row["typname"], type_modifier: row["atttypmod"], nullable: row["nullable"],
          default_sql: (expression unless generated || identity), identity:, generated:,
          generated_sql: (expression if generated), primary_key: name == primary_key,
          dimensions: row["attndims"].to_i, unique:
        )
      end
    end
  end
end
