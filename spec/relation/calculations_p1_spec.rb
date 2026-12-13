# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/sql_expression"

RSpec.describe "ValueRecord::Relation::Calculations P1 hardening" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  def with_transaction_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter, connection
    ensure
      connection.exec("ROLLBACK")
    end
  end

  def build_model(adapter, table_name, primary_key: :UNSET, class_name: "TestModel")
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Associations::Declarations
      extend ValueRecord::Querying
      extend ValueRecord::Persistence

      define_singleton_method(:name) { class_name }
    end
    klass.table_name = table_name
    klass.primary_key = primary_key unless primary_key.equal?(:UNSET)
    klass.adapter = adapter
    klass
  end

  describe "bounded distinct calculations and NullsFirst/NullsLast order unwrapping" do
    it "deduplicates before applying LIMIT/OFFSET when ordering by the counted/aggregated column" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE dup_values (id serial PRIMARY KEY, val integer)")
        connection.exec("INSERT INTO dup_values (val) VALUES (10), (10), (20), (30), (NULL), (NULL)")
        model = build_model(adapter, :dup_values, class_name: "DupValue")

        expect(model.select(:val).distinct.order(:val).limit(2).count).to eq(2)
        expect(model.distinct.order(:val).limit(2).count(:val)).to eq(2)
        expect(model.select(:val).distinct.order(:val).offset(1).limit(2).count).to eq(2)
        expect(model.distinct.order(:val).limit(2).sum(:val)).to eq(30)
        expect(model.distinct.order(:val).limit(2).average(:val)).to eq(BigDecimal(15))
        expect(model.distinct.order(:val).limit(2).minimum(:val)).to eq(10)
        expect(model.distinct.order(:val).limit(2).maximum(:val)).to eq(20)

        nulls_first = model.arel_table[:val].asc.nulls_first
        expect(model.select(:val).distinct.order(nulls_first).limit(2).count).to eq(1)
        expect(model.distinct.order(nulls_first).limit(2).sum(:val)).to eq(10)
      end
    end

    it "preserves distinctness on the target column when ordered by another column with limit" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE priced_items (id integer PRIMARY KEY, price integer NOT NULL, created_at integer)")
        connection.exec("INSERT INTO priced_items (id, price, created_at) VALUES (1, 10, 100), (2, 10, 200), (3, 20, 300), (4, 30, NULL)")
        model = build_model(adapter, :priced_items, class_name: "PricedItem")

        expect(model.order(:id).distinct.limit(10).sum(:price)).to eq(60)
        expect(model.order(:id).distinct.limit(10).average(:price)).to eq(BigDecimal(20))
        expect(model.order(:id).distinct.limit(10).count(:price)).to eq(3)
        expect(model.select(:price).distinct.order(:id).limit(10).count).to eq(3)

        expect(model.order(:id).distinct.limit(3).sum(:price)).to eq(30)
        expect(model.order(:id).distinct.limit(3).average(:price)).to eq(BigDecimal(15))
        expect(model.order(:id).distinct.limit(3).count(:price)).to eq(2)
        expect(model.order(:id).distinct.limit(2).sum(:price)).to eq(10)
      end
    end

    it "unwraps NullsFirst and NullsLast orderings cleanly in bounded distinct calculations" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE ordered_items (id integer PRIMARY KEY, amount integer NOT NULL, created_at integer)")
        connection.exec("INSERT INTO ordered_items (id, amount, created_at) VALUES (1, 10, 100), (2, 10, 200), (3, 20, 300), (4, 30, NULL)")
        model = build_model(adapter, :ordered_items, class_name: "OrderedItem")

        nulls_first = model.arel_table[:created_at].asc.nulls_first
        nulls_last = model.arel_table[:created_at].desc.nulls_last
        expect(model.distinct.order(nulls_first).limit(3).sum(:amount)).to eq(40)
        expect(model.distinct.order(nulls_last).limit(3).average(:amount)).to eq(BigDecimal(15))
        expect(model.distinct.order(nulls_first).limit(3).count(:amount)).to eq(2)
      end
    end
  end

  describe "aggregate projections in count" do
    it "wraps single aggregate projections in a subquery instead of nesting COUNT(...)" do
      with_transaction_adapter do |adapter, connection|
        TestSupport::Fixtures.seed!(connection)
        users = build_model(adapter, :users, class_name: "User")
        table = users.arel_table

        capture = adapter.capture_queries do
          users.select(table[:id].count).count
        end
        expect(capture.result).to eq(1)
        expect(capture.application_events.first.sql).to include("subquery_for_count")

        expect(users.select(table[:id].sum.as("total_id")).count).to eq(1)
        expect(users.select(table[:id].minimum).count).to eq(1)
        expect(users.select(table[:id].maximum).count).to eq(1)
        expect(users.select(table[:id].average).count).to eq(1)

        coalesced_sum = ValueRecord::Arel::Nodes::NamedFunction.new(
          "COALESCE",
          [table[:id].sum, ValueRecord::Arel::Nodes::Quoted.new(0)]
        )
        expect(users.select(coalesced_sum).count).to eq(1)

        string_agg = ValueRecord::Arel::Nodes::NamedFunction.new(
          "STRING_AGG",
          [table[:first_name], ValueRecord::Arel::Nodes::Quoted.new(",")]
        )
        expect(users.select(string_agg).count).to eq(1)

        expect(users.select(ValueRecord::SqlExpression.new("COUNT(*)")).count).to eq(1)
        expect(users.select(table[:id].count).having(table[:id].count.gt(100)).count).to eq(0)

        # Quoted text that looks like an aggregate call is not misclassified as an aggregate.
        expect(users.select(ValueRecord::SqlExpression.new("COALESCE(bio, 'count(1)')")).count).to eq(5)

        # Grouped count with an aggregate projection does not nest COUNT(COUNT(...)).
        expect(users.group(:company_id).select(table[:id].count).count).to eq(1 => 2, 2 => 2, nil => 1)
      end
    end
  end

  describe "ordinal GROUP BY for parameterized function expressions" do
    it "uses ordinal GROUP BY positions for functions containing BindParam, Quoted, Casted, or nested BoundSqlLiteral" do
      with_transaction_adapter do |adapter, connection|
        TestSupport::Fixtures.seed!(connection)
        users = build_model(adapter, :users, class_name: "User")
        table = users.arel_table

        expected_bio = {"Editor" => 1, "Designer" => 1, "Illustrator" => 1, "none" => 2}

        with_bind = ValueRecord::Arel::Nodes::NamedFunction.new(
          "COALESCE",
          [table[:bio], ValueRecord::Arel::Nodes::BindParam.new("none")]
        )
        bind_capture = adapter.capture_queries { users.group(with_bind).count }
        expect(bind_capture.result).to eq(expected_bio)
        expect(bind_capture.application_events.first.sql).to include("GROUP BY 1")

        with_quoted = ValueRecord::Arel::Nodes::NamedFunction.new(
          "COALESCE",
          [table[:bio], ValueRecord::Arel::Nodes::Quoted.new("none")]
        )
        expect(users.group(with_quoted).count).to eq(expected_bio)

        with_casted = ValueRecord::Arel::Nodes::NamedFunction.new(
          "COALESCE",
          [table[:bio], ValueRecord::Arel::Nodes::Casted.new("none", table[:bio])]
        )
        expect(users.group(with_casted).count).to eq(expected_bio)

        nested_func = ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [with_bind])
        expect(users.group(nested_func).count).to eq(
          "editor" => 1, "designer" => 1, "illustrator" => 1, "none" => 2
        )

        with_bound_sql = ValueRecord::Arel::Nodes::NamedFunction.new(
          "COALESCE",
          [table[:bio], ValueRecord::SqlExpression.new("?", "none")]
        )
        expect(users.group(with_bound_sql).count).to eq(expected_bio)

        multi_capture = adapter.capture_queries { users.group(:company_id, with_bind).count }
        expect(multi_capture.result).to eq(
          [1, "Editor"] => 1,
          [1, "none"] => 1,
          [2, "Designer"] => 1,
          [2, "Illustrator"] => 1,
          [nil, "none"] => 1
        )
        expect(multi_capture.application_events.first.sql).to include('GROUP BY "users"."company_id", 2')
      end
    end
  end

  describe "distinct.count primary key safety checks" do
    it "falls back to a subquery for views, nullable primary keys, and non-unique primary keys" do
      with_transaction_adapter do |adapter, connection|
        # 1. View with explicit primary_key = :id, duplicate id rows, and NULL id rows.
        connection.exec("CREATE TEMP TABLE raw_view_rows (id integer, label text)")
        connection.exec(<<~SQL)
          INSERT INTO raw_view_rows (id, label) VALUES
            (1, 'a'), (1, 'a'), (1, 'b'), (NULL, 'c'), (NULL, 'd')
        SQL
        connection.exec("CREATE TEMP VIEW dup_key_view AS SELECT id, label FROM raw_view_rows")
        view_model = build_model(adapter, :dup_key_view, primary_key: :id, class_name: "DupKeyView")

        view_capture = adapter.capture_queries { view_model.distinct.count }
        expect(view_capture.result).to eq(4)
        expect(view_capture.application_events.first.sql).to include("subquery_for_count")

        # 2. Table with nullable UNIQUE column configured as primary_key.
        connection.exec("CREATE TEMP TABLE nullable_pk_items (code text UNIQUE, label text)")
        connection.exec(<<~SQL)
          INSERT INTO nullable_pk_items (code, label) VALUES
            ('a', 'one'), (NULL, 'two'), (NULL, 'three'), (NULL, 'two')
        SQL
        nullable_model = build_model(adapter, :nullable_pk_items, primary_key: :code, class_name: "NullablePkItem")

        nullable_capture = adapter.capture_queries { nullable_model.distinct.count }
        expect(nullable_capture.result).to eq(3)
        expect(nullable_capture.application_events.first.sql).to include("subquery_for_count")

        # 3. Table with non-unique NOT NULL column configured as primary_key.
        connection.exec("CREATE TEMP TABLE non_unique_pk_items (code text NOT NULL, label text)")
        connection.exec(<<~SQL)
          INSERT INTO non_unique_pk_items (code, label) VALUES
            ('a', 'one'), ('a', 'one'), ('a', 'two'), ('b', 'three')
        SQL
        non_unique_model = build_model(adapter, :non_unique_pk_items, primary_key: :code, class_name: "NonUniquePkItem")

        non_unique_capture = adapter.capture_queries { non_unique_model.distinct.count }
        expect(non_unique_capture.result).to eq(3)
        expect(non_unique_capture.application_events.first.sql).to include("subquery_for_count")

        # 4. Real unique NOT NULL primary key still optimizes to COUNT(DISTINCT pk) with 0 warm schema queries.
        connection.exec("CREATE TEMP TABLE valid_unique_pk_items (slug text NOT NULL UNIQUE, label text)")
        connection.exec("INSERT INTO valid_unique_pk_items (slug, label) VALUES ('x', 'one'), ('y', 'two')")
        valid_model = build_model(adapter, :valid_unique_pk_items, primary_key: :slug, class_name: "ValidUniquePkItem")
        valid_model.table_metadata

        valid_capture = adapter.capture_queries(include_schema: true) { valid_model.distinct.count }
        expect(valid_capture.result).to eq(2)
        expect(valid_capture.schema_events).to be_empty
        expect(valid_capture.application_events.first.sql).to include('COUNT(DISTINCT "valid_unique_pk_items"."slug")')
      end
    end
  end

  describe "custom type registries and field: keyword passing" do
    it "works with a custom type_registry implementing only for_column and resolve! (no resolve_or_nil)" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE custom_reg_items (id integer PRIMARY KEY, label text, amount integer, address inet)")
        connection.exec("INSERT INTO custom_reg_items VALUES (1, 'alpha', 10, '192.0.2.1'), (2, 'alpha', 20, '192.0.2.2'), (3, 'beta', 30, '192.0.2.3')")

        inet_codec = Class.new do
          def cast(value) = value
          def serialize(value) = value
          def deserialize(value) = "inet:#{value}"
        end.new.freeze

        base_registry = ValueRecord::Types.default_registry
        minimal_registry = Class.new do
          define_method(:for_column) do |column|
            return inet_codec if column.type_name == "inet"

            base_registry.for_column(column)
          end

          define_method(:resolve!) do |key = nil, type_name: key, oid: nil|
            base_registry.resolve!(type_name:, oid:)
          end
        end.new.freeze

        expect(minimal_registry).not_to respond_to(:resolve_or_nil)

        model = build_model(adapter, :custom_reg_items, class_name: "CustomRegItem")
        model.type_registry = minimal_registry

        expect(model.order(:id).pluck(:id, :label, :address)).to eq([
          [1, "alpha", "inet:192.0.2.1"],
          [2, "alpha", "inet:192.0.2.2"],
          [3, "beta", "inet:192.0.2.3"]
        ])
        expect(model.count).to eq(3)
        expect(model.sum(:amount)).to eq(60)
        expect(model.minimum(:address)).to eq("inet:192.0.2.1")
        expect(model.maximum(:address)).to eq("inet:192.0.2.3")
        expect(model.average(:amount)).to eq(BigDecimal(20))
        expect(model.group(:label).sum(:amount)).to eq("alpha" => 30, "beta" => 30)
        expect(model.group(:address).count).to eq(
          "inet:192.0.2.1" => 1,
          "inet:192.0.2.2" => 1,
          "inet:192.0.2.3" => 1
        )
      end
    end

    it "passes field: to registry codecs requiring field: and supports 1-arg registry codecs across pluck, group, and aggregates" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE codec_field_items (id integer PRIMARY KEY, tag text, code text, amount integer)")
        connection.exec("INSERT INTO codec_field_items VALUES (1, 'g1', 'a', 10), (2, 'g1', 'b', 20), (3, 'g2', 'c', 30)")

        field_requiring_codec = Class.new do
          def cast(value, field:) = value
          def serialize(value, field:) = value
          def deserialize(value, field:) = "#{field}:#{value}"
        end.new.freeze

        one_arg_int_codec = Class.new do
          def cast(value) = Integer(value, 10)
          def serialize(value) = value.to_s
          def deserialize(value) = Integer(value, 10) * 10
        end.new.freeze

        registry = ValueRecord::Types.default_registry
          .register(codec: field_requiring_codec, type_name: :text, oid: 25)
          .register(codec: one_arg_int_codec, type_name: :integer, oid: 23)

        model = build_model(adapter, :codec_field_items, class_name: "CodecFieldItem")
        model.type_registry = registry

        expect(model.order(:id).pluck(:tag, :code)).to eq([
          ["tag:g1", "code:a"],
          ["tag:g1", "code:b"],
          ["tag:g2", "code:c"]
        ])
        expect(model.group(:tag).count).to eq("tag:g1" => 2, "tag:g2" => 1)
        expect(model.group(:tag, :code).count).to eq(
          ["tag:g1", "code:a"] => 1,
          ["tag:g1", "code:b"] => 1,
          ["tag:g2", "code:c"] => 1
        )
        expect(model.minimum(:code)).to eq("code:a")
        expect(model.maximum(:code)).to eq("code:c")
        expect(model.group(:tag).minimum(:code)).to eq("tag:g1" => "code:a", "tag:g2" => "code:c")
        expect(model.minimum(:amount)).to eq(100)
        expect(model.group(:tag).maximum(:amount)).to eq("tag:g1" => 200, "tag:g2" => 300)
      end
    end
  end

  describe "model.attribute_types overrides in grouped and ungrouped calculations" do
    it "applies explicit attribute_types codecs (including unregistered PG types like inet) to group keys and aggregates" do
      with_transaction_adapter do |adapter, connection|
        connection.exec(<<~SQL)
          CREATE TEMP TABLE net_events (
            id integer PRIMARY KEY,
            address inet,
            amount numeric(10, 2),
            val integer,
            code integer,
            big_val bigint
          )
        SQL
        connection.exec(<<~SQL)
          INSERT INTO net_events VALUES
            (1, '192.0.2.1', 10.25, 23, 4, 100),
            (2, '192.0.2.1', 20.50, 45, 6, 200),
            (3, '192.0.2.2', 30.25, 12, 8, 300)
        SQL

        inet_codec = Class.new do
          def cast(value) = value
          def serialize(value) = value
          def deserialize(value) = value.nil? ? nil : "addr:#{value}"
        end.new

        money_codec = Class.new do
          def cast(value) = value
          def serialize(value) = value
          def deserialize(value) = value.nil? ? nil : "usd:#{BigDecimal(value).to_s("F")}"
        end.new

        wire_codec = Class.new do
          def cast(value) = raise("unexpected cast")
          def deserialize(value, field:) = value.nil? ? nil : {field => value.reverse}
        end.new

        cast_only = Class.new do
          def cast(value) = value.nil? ? nil : value + 1
        end.new

        bigint_cast_only = Class.new do
          def cast(value)
            raise TypeError, "expected Integer, got #{value.class}" unless value.nil? || value.is_a?(Integer)

            value.nil? ? nil : value * 2
          end
        end.new

        model = build_model(adapter, :net_events, class_name: "NetEvent")
        model.attribute_types = {
          address: inet_codec,
          amount: money_codec,
          val: wire_codec,
          code: cast_only,
          big_val: bigint_cast_only
        }

        # Unregistered PG type (inet) works in group, minimum, maximum without UnknownTypeError.
        expect(model.group(:address).count).to eq("addr:192.0.2.1" => 2, "addr:192.0.2.2" => 1)
        expect(model.minimum(:address)).to eq("addr:192.0.2.1")
        expect(model.maximum(:address)).to eq("addr:192.0.2.2")
        expect(model.group(:address).minimum(:address)).to eq(
          "addr:192.0.2.1" => "addr:192.0.2.1",
          "addr:192.0.2.2" => "addr:192.0.2.2"
        )

        # count always returns Integer even on overridden columns.
        expect(model.count(:address)).to eq(3)
        expect(model.count(:val)).to eq(3)
        expect(model.count(:code)).to eq(3)

        # Full deserialize override receives raw wire strings and field: keyword.
        expect(model.minimum(:val)).to eq(val: "21")
        expect(model.maximum(:val)).to eq(val: "54")
        expect(model.group(:val).count).to eq(
          {val: "32"} => 1,
          {val: "54"} => 1,
          {val: "21"} => 1
        )

        # Numeric full override applies to sum and average (matching OID 1700).
        expect(model.sum(:amount)).to eq("usd:61.0")
        expect(model.average(:amount)).to eq("usd:20.3333333333333333")
        expect(model.group(:address).sum(:amount)).to eq(
          "addr:192.0.2.1" => "usd:30.75",
          "addr:192.0.2.2" => "usd:30.25"
        )

        # Cast-only override applies to group, minimum, maximum, and sum (keeping bigint sum as Integer).
        expect(model.group(:code).count).to eq(5 => 1, 7 => 1, 9 => 1)
        expect(model.minimum(:code)).to eq(5)
        expect(model.maximum(:code)).to eq(9)
        expect(model.sum(:code)).to eq(19)
        expect(model.sum(:big_val)).to eq(1200)

        # Average on an overridden integer column (widened to numeric OID 1700) decodes cleanly as BigDecimal.
        expect(model.where(id: [1, 3]).average(:val)).to eq(BigDecimal("17.5"))
        expect(model.average(:val)).to eq(BigDecimal("26.6666666666666667"))

        # Empty match preserves nil/0 semantics without calling override codecs on SQL NULL.
        expect(model.where(id: 999).minimum(:code)).to be_nil
        expect(model.where(id: 999).maximum(:val)).to be_nil
        expect(model.where(id: 999).sum(:code)).to eq(0)
        expect(model.where(id: 999).sum(:amount)).to eq(0)
        expect(model.where(id: 999).average(:amount)).to be_nil

        # Unregistered PG type (interval) works in sum and average with an explicit attribute_types codec.
        connection.exec("CREATE TEMP TABLE timed_jobs (id integer PRIMARY KEY, duration interval)")
        connection.exec("INSERT INTO timed_jobs VALUES (1, '1 hour'), (2, '3 hours')")
        interval_codec = Class.new do
          def cast(value) = value
          def serialize(value) = value
          def deserialize(value, field:) = value.nil? ? nil : "#{field}=#{value}"
        end.new
        timed_model = build_model(adapter, :timed_jobs, class_name: "TimedJob")
        timed_model.attribute_types = {duration: interval_codec}
        expect(timed_model.sum(:duration)).to eq("duration=04:00:00")
        expect(timed_model.average(:duration)).to eq("duration=02:00:00")
      end
    end
  end

  describe "deep-freezing custom codec keys and values" do
    it "deep-freezes mutable custom codec results in grouped hashes, aggregates, and pluck" do
      with_transaction_adapter do |adapter, connection|
        connection.exec("CREATE TEMP TABLE mutable_items (id integer PRIMARY KEY, tag text, label text)")
        connection.exec("INSERT INTO mutable_items VALUES (1, 'g1', 'alpha'), (2, 'g1', 'beta'), (3, 'g2', 'gamma')")

        mutable_registry_codec = Class.new do
          def cast(value) = [value, {nested: value.dup}]
          def serialize(value) = value.is_a?(Array) ? value.first : value
          def deserialize(value) = value.nil? ? nil : [value.dup, {nested: value.dup}]
        end.new.freeze

        registry_model = build_model(adapter, :mutable_items, class_name: "MutableRegistryItem")
        registry_model.type_registry = ValueRecord::Types.default_registry.register(
          codec: mutable_registry_codec,
          type_name: :text,
          oid: 25
        )

        grouped_counts = registry_model.group(:tag).count
        expect(grouped_counts).to be_frozen
        key = grouped_counts.keys.first
        expect(key).to be_frozen
        expect(key[0]).to be_frozen
        expect(key[1]).to be_frozen
        expect(key[1][:nested]).to be_frozen
        expect { key << :mutated }.to raise_error(FrozenError)
        expect(grouped_counts[key]).to eq(grouped_counts.fetch(key))

        multi_grouped = registry_model.group(:tag, :label).count
        expect(multi_grouped).to be_frozen
        multi_key = multi_grouped.keys.first
        expect(multi_key).to be_frozen
        expect(multi_key[0]).to be_frozen
        expect(multi_key[0][1][:nested]).to be_frozen
        expect(multi_key[1][1][:nested]).to be_frozen

        grouped_mins = registry_model.group(:tag).minimum(:label)
        grouped_mins.each do |k, v|
          expect(k).to be_frozen
          expect(k[1][:nested]).to be_frozen
          expect(v).to be_frozen
          expect(v[1][:nested]).to be_frozen
        end

        min_val = registry_model.minimum(:label)
        expect(min_val).to be_frozen
        expect(min_val[1][:nested]).to be_frozen

        plucked = registry_model.order(:id).pluck(:tag, :label)
        expect(plucked).to be_frozen
        plucked.each do |row|
          expect(row).to be_frozen
          row.each do |val|
            expect(val).to be_frozen
            expect(val[1][:nested]).to be_frozen
          end
        end

        # Also verify deep-freezing for mutable attribute_types overrides.
        override_model = build_model(adapter, :mutable_items, class_name: "MutableOverrideItem")
        override_model.attribute_types = {tag: mutable_registry_codec, label: mutable_registry_codec}

        override_grouped = override_model.group(:tag).maximum(:label)
        expect(override_grouped).to be_frozen
        override_grouped.each do |k, v|
          expect(k).to be_frozen
          expect(k[1][:nested]).to be_frozen
          expect(v).to be_frozen
          expect(v[1][:nested]).to be_frozen
          expect { k << :mutated }.to raise_error(FrozenError)
        end
      end
    end
  end
end
