# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Arel visitors, nodes, and compilers P0 hardening" do
  describe "single-child And grouping inside outer AND" do
    it "parenthesizes single-child And wrapping BoundSqlLiteral, Or, or SqlLiteral without double-wrapping Grouping" do
      visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      items = ValueRecord::Arel::Table.new(:items)
      nodes = ValueRecord::Arel::Nodes

      sql_expr = ValueRecord::SqlExpression.new("role = ? OR role = ?", "admin", "staff")
      wrapped_expr = nodes::And.new([sql_expr])
      nested_expr = nodes::And.new([nodes::And.new([sql_expr])])
      wrapped_or = nodes::And.new([nodes::Or.new([items[:role].eq("admin"), items[:role].eq("staff")])])
      wrapped_literal = nodes::And.new([ValueRecord::Arel.sql("role = 'admin' OR role = 'staff'")])
      already_grouped = nodes::And.new([nodes::Grouping.new(sql_expr)])

      compiled_expr = ValueRecord::Arel::Compiler.compile(
        items.from.project(items[:id]).where(wrapped_expr).where(items[:tenant_id].eq(nodes::BindParam.new(1)))
      )
      expect(compiled_expr.sql).to eq(
        'SELECT "items"."id" FROM "items" WHERE (role = $1 OR role = $2) AND "items"."tenant_id" = $3'
      )
      expect(compiled_expr.binds).to eq(["admin", "staff", 1])

      compiled_nested = ValueRecord::Arel::Compiler.compile(
        items.from.project(items[:id]).where(nested_expr).where(items[:tenant_id].eq(nodes::BindParam.new(1)))
      )
      expect(compiled_nested.sql).to eq(
        'SELECT "items"."id" FROM "items" WHERE (role = $1 OR role = $2) AND "items"."tenant_id" = $3'
      )

      expect(visitor.compile(nodes::And.new([wrapped_or, items[:tenant_id].eq(1)]))).to eq(
        '("items"."role" = \'admin\' OR "items"."role" = \'staff\') AND "items"."tenant_id" = 1'
      )
      expect(visitor.compile(nodes::And.new([wrapped_literal, items[:tenant_id].eq(1)]))).to eq(
        '(role = \'admin\' OR role = \'staff\') AND "items"."tenant_id" = 1'
      )
      expect(
        ValueRecord::Arel::Compiler.compile(
          items.from.project(items[:id]).where(already_grouped).where(items[:tenant_id].eq(nodes::BindParam.new(1)))
        ).sql
      ).to eq(
        'SELECT "items"."id" FROM "items" WHERE (role = $1 OR role = $2) AND "items"."tenant_id" = $3'
      )
    end

    it "keeps tenant scoping intact in live PostgreSQL when a single-child And wraps an OR SqlExpression" do
      TestSupport::TestDatabase.setup!
      begin
        TestSupport::TestDatabase.with_connection do |connection|
          connection.exec("BEGIN")
          TestSupport::Fixtures.seed!(connection)
          adapter = ValueRecord::Adapter.from_connection(connection)
          user_model = Class.new(ValueRecord::Record) do
            self.table_name = :users
            self.adapter = adapter
          end

          expr = ValueRecord::SqlExpression.new("first_name = ? OR first_name = ?", "Alex", "Sam")
          scope = user_model.where(ValueRecord::Arel::Nodes::And.new([expr])).where(company_id: 1)

          expect(scope.compiled_query.sql).to eq(
            'SELECT "users".* FROM "users" WHERE (first_name = $1 OR first_name = $2) AND "users"."company_id" = $3'
          )
          expect(scope.compiled_query.binds).to eq(["Alex", "Sam", "1"])
          expect(scope.order(:id).pluck(:id)).to eq([42, 43])
        ensure
          connection.exec("ROLLBACK")
        end
      ensure
        TestSupport::TestDatabase.reset!
      end
    end
  end

  describe "compound operand grouping in comparison, IN, BETWEEN, MATCHES, and IS [NOT] DISTINCT FROM" do
    it "parenthesizes compound, logical, and SqlExpression operands without over-wrapping simple or grouped nodes" do
      to_sql = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      t = ValueRecord::Arel::Table.new(:t)
      nodes = ValueRecord::Arel::Nodes
      expr = ValueRecord::SqlExpression.new("a OR b")
      compile_pg = ->(node) { ValueRecord::Arel::Compiler.compile(node, bind_casted_literals: true) }

      expect(compile_pg.call(expr.eq(false)).sql).to eq("(a OR b) = $1")
      expect(compile_pg.call(t[:flag].eq(expr)).sql).to eq('"t"."flag" = (a OR b)')
      expect(compile_pg.call(t[:a].eq(true).and(t[:b].eq(true)).is_not_distinct_from(false)).sql).to eq(
        '("t"."a" = $1 AND "t"."b" = $2) IS NOT DISTINCT FROM $3'
      )
      expect(compile_pg.call(t[:a].eq(true).not.is_not_distinct_from(false)).sql).to eq(
        '(NOT ("t"."a" = $1)) IS NOT DISTINCT FROM $2'
      )
      expect(compile_pg.call(t[:a].eq(true).and(t[:b].eq(true)).eq(false)).sql).to eq(
        '("t"."a" = $1 AND "t"."b" = $2) = $3'
      )

      # Cover remaining comparison operators, IN/NOT IN, BETWEEN, MATCHES, and ToSql DISTINCT FROM.
      expect(compile_pg.call(expr.not_eq(false)).sql).to eq("(a OR b) != $1")
      expect(compile_pg.call(expr.eq(nil)).sql).to eq("(a OR b) IS NULL")
      expect(compile_pg.call(expr.gt(t[:x])).sql).to eq('(a OR b) > "t"."x"')
      expect(compile_pg.call(t[:x].lteq(expr)).sql).to eq('"t"."x" <= (a OR b)')
      expect(compile_pg.call(expr.in([true, false])).sql).to eq("(a OR b) IN ($1, $2)")
      expect(compile_pg.call(t[:a].eq(true).not_in([false])).sql).to eq('("t"."a" = $1) NOT IN ($2)')
      between_node = nodes::Between.new(
        expr,
        nodes::And.new([ValueRecord::SqlExpression.new("c + 1"), ValueRecord::SqlExpression.new("d + 1")])
      )
      expect(compile_pg.call(between_node).sql).to eq(
        "(a OR b) BETWEEN (c + 1) AND (d + 1)"
      )
      expect(compile_pg.call(t[:x].between(1..10)).sql).to eq('"t"."x" BETWEEN $1 AND $2')
      expect(compile_pg.call(expr.matches(ValueRecord::SqlExpression.new("p || '%'"))).sql).to eq(
        "(a OR b) ILIKE (p || '%')"
      )
      expect(compile_pg.call(expr.does_not_match("%x%", nil, true)).sql).to eq("(a OR b) NOT LIKE $1")
      expect(compile_pg.call(t[:flag].is_distinct_from(t[:a].eq(true).and(t[:b].eq(true)))).sql).to eq(
        '"t"."flag" IS DISTINCT FROM ("t"."a" = $1 AND "t"."b" = $2)'
      )
      expect(to_sql.compile(expr.is_distinct_from(true))).to eq(
        "CASE WHEN (a OR b) = TRUE OR ((a OR b) IS NULL AND TRUE IS NULL) THEN 0 ELSE 1 END = 1"
      )
      expect(to_sql.compile(expr.is_not_distinct_from(nil))).to eq("(a OR b) IS NULL")

      # Already-grouped nodes and simple expressions are not double-wrapped.
      expect(compile_pg.call(nodes::Grouping.new(expr).eq(false)).sql).to eq("(a OR b) = $1")
      expect(compile_pg.call(t[:a].eq(true).or(t[:b].eq(true)).eq(false)).sql).to eq(
        '("t"."a" = $1 OR "t"."b" = $2) = $3'
      )
      expect(to_sql.compile(ValueRecord::Arel.sql("col").eq(1))).to eq("col = 1")
      expect(compile_pg.call(t[:id].count.gt(1)).sql).to eq('COUNT("t"."id") > $1')
    end

    it "executes all five compound-operand repros cleanly on live PostgreSQL" do
      TestSupport::TestDatabase.setup!
      begin
        TestSupport::TestDatabase.with_connection do |connection|
          connection.exec("BEGIN")
          connection.exec(<<~SQL)
            CREATE TEMP TABLE flag_items (
              id integer PRIMARY KEY,
              a boolean,
              b boolean,
              flag boolean
            )
          SQL
          connection.exec(<<~SQL)
            INSERT INTO flag_items (id, a, b, flag) VALUES
              (1, true,  true,  true),
              (2, true,  false, true),
              (3, false, false, false),
              (4, false, NULL,  false)
          SQL

          adapter = ValueRecord::Adapter.from_connection(connection)
          flag_model = Class.new(ValueRecord::Record) do
            self.table_name = :flag_items
            self.adapter = adapter
          end
          t = flag_model.arel_table

          repro_1 = flag_model.where(ValueRecord::SqlExpression.new("a OR b").eq(false)).order(:id)
          expect(repro_1.compiled_query.sql).to eq('SELECT "flag_items".* FROM "flag_items" WHERE (a OR b) = $1 ORDER BY "flag_items"."id" ASC')
          expect(repro_1.pluck(:id)).to eq([3])

          repro_2 = flag_model.where(t[:flag].eq(ValueRecord::SqlExpression.new("a OR b"))).order(:id)
          expect(repro_2.compiled_query.sql).to eq('SELECT "flag_items".* FROM "flag_items" WHERE "flag_items"."flag" = (a OR b) ORDER BY "flag_items"."id" ASC')
          expect(repro_2.pluck(:id)).to eq([1, 2, 3])

          repro_3 = flag_model.where(t[:a].eq(true).and(t[:b].eq(true)).is_not_distinct_from(false)).order(:id)
          expect(repro_3.compiled_query.sql).to eq(
            'SELECT "flag_items".* FROM "flag_items" WHERE ("flag_items"."a" = $1 AND "flag_items"."b" = $2) IS NOT DISTINCT FROM $3 ORDER BY "flag_items"."id" ASC'
          )
          expect(repro_3.pluck(:id)).to eq([2, 3, 4])

          repro_4 = flag_model.where(t[:a].eq(true).not.is_not_distinct_from(false)).order(:id)
          expect(repro_4.compiled_query.sql).to eq(
            'SELECT "flag_items".* FROM "flag_items" WHERE (NOT ("flag_items"."a" = $1)) IS NOT DISTINCT FROM $2 ORDER BY "flag_items"."id" ASC'
          )
          expect(repro_4.pluck(:id)).to eq([1, 2])

          repro_5 = flag_model.where(t[:a].eq(true).and(t[:b].eq(true)).eq(false)).order(:id)
          expect(repro_5.compiled_query.sql).to eq(
            'SELECT "flag_items".* FROM "flag_items" WHERE ("flag_items"."a" = $1 AND "flag_items"."b" = $2) = $3 ORDER BY "flag_items"."id" ASC'
          )
          expect(repro_5.pluck(:id)).to eq([2, 3, 4])
        ensure
          connection.exec("ROLLBACK")
        end
      ensure
        TestSupport::TestDatabase.reset!
      end
    end
  end

  describe "BindValue#value_for_database field: keyword propagation" do
    it "passes field: as a Symbol when the serializer accepts field: or **kwargs and skips it for arity-1 serializers" do
      optional_field = Object.new
      def optional_field.serialize(value, field: nil) = "#{field.inspect}:#{value}"

      required_field = Object.new
      def required_field.serialize(value, field:) = "#{field.inspect}:#{value}"

      keyrest_field = Object.new
      def keyrest_field.serialize(value, **opts) = "#{opts[:field].inspect}:#{value}"

      legacy_codec = Object.new
      def legacy_codec.serialize(value) = value.upcase

      expect(ValueRecord::Arel::BindValue.new(name: "email", value: "a", type: optional_field).value_for_database).to eq(":email:a")
      expect(ValueRecord::Arel::BindValue.new(name: :email, value: "a", type: required_field).value_for_database).to eq(":email:a")
      expect(ValueRecord::Arel::BindValue.new(name: "email", value: "a", type: keyrest_field).value_for_database).to eq(":email:a")
      expect(ValueRecord::Arel::BindValue.new(name: nil, value: "a", type: optional_field).value_for_database).to eq("nil:a")
      expect(ValueRecord::Arel::BindValue.new(name: "email", value: "a", type: legacy_codec).value_for_database).to eq("A")

      write_query = ValueRecord::Arel::WriteCompiler.compile_update(
        table: :items,
        assignments: {code: "abc"},
        where: {id: "k1"},
        types: {code: optional_field, id: required_field}
      )
      expect(write_query.binds).to eq([":code:abc", ":id:k1"])
    end

    it "serializes registry codecs inspecting field: identically across create!, find, where, update!, and delete!" do
      TestSupport::TestDatabase.setup!
      begin
        TestSupport::TestDatabase.with_connection do |connection|
          connection.exec("BEGIN")
          connection.exec(<<~SQL)
            CREATE TEMP TABLE tagged_items (
              id text PRIMARY KEY,
              label text NOT NULL
            )
          SQL

          field_tagging_codec = Object.new
          def field_tagging_codec.type_name = :text
          def field_tagging_codec.cast(value, field: nil) = value&.to_s
          def field_tagging_codec.serialize(value, field: nil) = value.nil? ? nil : "#{field}:#{value}"
          def field_tagging_codec.deserialize(value, field: nil) = value&.delete_prefix("#{field}:")
          field_tagging_codec.freeze

          adapter = ValueRecord::Adapter.from_connection(connection)
          custom_registry = ValueRecord::Types.default_registry.register(
            codec: field_tagging_codec,
            type_name: :text,
            oid: 25
          )
          item_model = Class.new(ValueRecord::Record) do
            self.table_name = :tagged_items
            self.adapter = adapter
            self.type_registry = custom_registry
          end

          created = item_model.create!(id: "k1", label: "hello")
          expect(created.id).to eq("k1")
          expect(created.label).to eq("hello")
          raw = connection.exec("SELECT id, label FROM tagged_items").to_a
          expect(raw).to eq([{"id" => "id:k1", "label" => "label:hello"}])

          found = item_model.find("k1")
          expect(found).to eq(created)

          matched = item_model.where(label: "hello").to_a
          expect(matched).to eq([created])

          updated = item_model.update!("k1", label: "world")
          expect(updated.label).to eq("world")
          expect(item_model.where(label: "world").to_a).to eq([updated])

          snapshot_updated = item_model.update!(updated.with(label: "again"))
          expect(snapshot_updated.label).to eq("again")
          expect(item_model.where(label: "again").to_a).to eq([snapshot_updated])

          deleted = item_model.delete!("k1")
          expect(deleted.id).to eq("k1")
          expect(item_model.where(id: "k1").to_a).to eq([])
        ensure
          connection.exec("ROLLBACK")
        end
      ensure
        TestSupport::TestDatabase.reset!
      end
    end
  end

  describe "deep-freezing and copying bind values in WriteCompiler and CompiledQuery" do
    it "isolates WriteCompiler delete, insert, update, and Arel-predicate binds from caller mutations" do
      key = +"A"
      delete_q = ValueRecord::Arel::WriteCompiler.compile_delete(table: :items, where: {id: key})
      key.replace("B")

      expect(delete_q.binds).to eq(["A"])
      expect(delete_q.binds).to be_frozen
      expect(delete_q.binds.first).to be_frozen
      expect(key).to eq("B")

      name = +"alpha"
      tags = [+"one", +"two"]
      insert_q = ValueRecord::Arel::WriteCompiler.compile_insert(table: :items, values: {name: name, tags: tags})
      name.replace("beta")
      tags[0].replace("changed")
      tags << "three"

      expect(insert_q.binds).to eq(["alpha", ["one", "two"]])
      expect(insert_q.binds[0]).to be_frozen
      expect(insert_q.binds[1]).to be_frozen
      expect(insert_q.binds[1][0]).to be_frozen

      meta = {label: +"draft"}
      where_key = +"k1"
      update_q = ValueRecord::Arel::WriteCompiler.compile_update(
        table: :items,
        assignments: {meta: meta},
        where: {id: where_key}
      )
      meta[:label].replace("mutated")
      meta[:extra] = true
      where_key.replace("k2")

      expect(update_q.binds).to eq([{label: "draft"}, "k1"])
      expect(update_q.binds[0]).to be_frozen
      expect(update_q.binds[0][:label]).to be_frozen
      expect(update_q.binds[1]).to be_frozen

      items = ValueRecord::Arel::Table.new(:items)
      pred_key = +"pred"
      pred_delete = ValueRecord::Arel::WriteCompiler.compile_delete(table: items, where: items[:id].eq(pred_key))
      pred_key.replace("mutated")

      expect(pred_delete.binds).to eq(["pred"])
      expect(pred_delete.binds.first).to be_frozen
    end

    it "deep-copies and freezes raw binds in CompiledQuery#initialize and Compiler.compile" do
      raw = +"secret"
      nested = {items: [+"x"]}
      input_binds = [raw, nested]
      query = ValueRecord::Arel::CompiledQuery.new(sql: +"SELECT $1, $2", binds: input_binds)

      raw.replace("changed")
      nested[:items][0].replace("y")
      input_binds << "extra"

      expect(query.binds).to eq(["secret", {items: ["x"]}])
      expect(query.binds).to be_frozen
      expect(query.binds[0]).to be_frozen
      expect(query.binds[1]).to be_frozen
      expect(query.binds[1][:items]).to be_frozen
      expect(query.binds[1][:items][0]).to be_frozen

      t = ValueRecord::Arel::Table.new(:items)
      param_val = +"hello"
      compiled = ValueRecord::Arel::Compiler.compile(t.from.project(t[:id]).where(t[:name].eq(ValueRecord::Arel::Nodes::BindParam.new(param_val))))
      param_val.replace("bye")

      expect(compiled.binds).to eq(["hello"])
      expect(compiled.binds.first).to be_frozen
    end
  end

  describe "strict value equality in BindParam, Quoted/Unary, and BindValue" do
    it "distinguishes 1 from 1.0 and keeps NaN hash-consistent on BindParam, Quoted, Unary, and BindValue" do
      nodes = ValueRecord::Arel::Nodes
      bv_int = ValueRecord::Arel::BindValue.new(name: :code, value: 1)
      bv_float = ValueRecord::Arel::BindValue.new(name: :code, value: 1.0)
      bv_int_dup = ValueRecord::Arel::BindValue.new(name: :code, value: 1)

      expect(nodes::BindParam.new(1).eql?(nodes::BindParam.new(1.0))).to be(false)
      expect(nodes::BindParam.new(1) == nodes::BindParam.new(1.0)).to be(false)
      expect(nodes::BindParam.new(1).eql?(nodes::BindParam.new(1))).to be(true)
      expect(nodes::BindParam.new(1).hash).to eq(nodes::BindParam.new(1).hash)
      expect(nodes::BindParam.new(Float::NAN).eql?(nodes::BindParam.new(Float::NAN))).to be(true)
      expect(nodes::BindParam.new(Float::NAN).hash).to eq(nodes::BindParam.new(Float::NAN).hash)

      expect(nodes::BindParam.new(bv_int).eql?(nodes::BindParam.new(bv_float))).to be(false)
      expect(nodes::BindParam.new(bv_int) == nodes::BindParam.new(bv_float)).to be(false)
      expect(nodes::BindParam.new(bv_int).eql?(nodes::BindParam.new(bv_int_dup))).to be(true)
      expect(nodes::BindParam.new(bv_int).hash).to eq(nodes::BindParam.new(bv_int_dup).hash)

      expect(nodes::Quoted.new(1).eql?(nodes::Quoted.new(1.0))).to be(false)
      expect(nodes::Quoted.new(1) == nodes::Quoted.new(1.0)).to be(false)
      expect(nodes::Quoted.new(1).eql?(nodes::Quoted.new(1))).to be(true)
      expect(nodes::Quoted.new(1).hash).to eq(nodes::Quoted.new(1).hash)
      expect(nodes::Quoted.new(Float::NAN).eql?(nodes::Quoted.new(Float::NAN))).to be(true)
      expect(nodes::Quoted.new(Float::NAN).hash).to eq(nodes::Quoted.new(Float::NAN).hash)
      expect(nodes::Limit.new(1).eql?(nodes::Limit.new(1.0))).to be(false)

      attr = ValueRecord::Arel::Table.new(:metrics)[:score]
      expect(nodes::Casted.new(1, attr).eql?(nodes::Casted.new(1.0, attr))).to be(false)
      expect(nodes::Casted.new(Float::NAN, attr).eql?(nodes::Casted.new(Float::NAN, attr))).to be(true)
      expect(nodes::Casted.new(Float::NAN, attr).hash).to eq(nodes::Casted.new(Float::NAN, attr).hash)
    end

    it "does not deduplicate distinct 1 vs 1.0 binds in WhereClause#or or Relation#or" do
      nodes = ValueRecord::Arel::Nodes
      t = ValueRecord::Arel::Table.new(:metrics)

      left_clause = ValueRecord::Relation::WhereClause.new([t[:score].eq(nodes::BindParam.new(1))])
      right_clause = ValueRecord::Relation::WhereClause.new([t[:score].eq(nodes::BindParam.new(1.0))])
      expect(left_clause == right_clause).to be(false)

      combined = left_clause.or(right_clause)
      compiled = ValueRecord::Arel::Compiler.compile(combined.ast)
      expect(compiled.sql).to eq('("metrics"."score" = $1 OR "metrics"."score" = $2)')
      expect(compiled.binds).to eq([1, 1.0])
      expect(compiled.binds.map(&:class)).to eq([Integer, Float])

      TestSupport::TestDatabase.setup!
      begin
        TestSupport::TestDatabase.with_connection do |connection|
          connection.exec("BEGIN")
          connection.exec(<<~SQL)
            CREATE TEMP TABLE json_items (
              id integer PRIMARY KEY,
              payload jsonb NOT NULL
            )
          SQL
          connection.exec(<<~SQL)
            INSERT INTO json_items (id, payload) VALUES
              (1, '1'::jsonb),
              (2, '1.0'::jsonb),
              (3, '2'::jsonb)
          SQL

          adapter = ValueRecord::Adapter.from_connection(connection)
          json_model = Class.new(ValueRecord::Record) do
            self.table_name = :json_items
            self.adapter = adapter
          end
          jt = json_model.arel_table

          scope = json_model.where(jt[:payload].eq(nodes::BindParam.new(1)))
            .or(json_model.where(jt[:payload].eq(nodes::BindParam.new(1.0))))
            .order(:id)

          expect(scope.compiled_query.sql).to eq(
            'SELECT "json_items".* FROM "json_items" WHERE ("json_items"."payload" = $1 OR "json_items"."payload" = $2) ORDER BY "json_items"."id" ASC'
          )
          expect(scope.compiled_query.binds).to eq([1, 1.0])
          expect(scope.compiled_query.binds.map(&:class)).to eq([Integer, Float])
          expect(scope.pluck(:id)).to eq([1, 2])
        ensure
          connection.exec("ROLLBACK")
        end
      ensure
        TestSupport::TestDatabase.reset!
      end
    end
  end
end
