# frozen_string_literal: true

require "bigdecimal"
require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation, "scalar reads" do
  it "loads and short-circuits scalar reads without pg or Rails", :isolation do
    script = <<~'RUBY'
      require "value_record"
      class User < ValueRecord::Record
      end

      abort unless User.none.pluck(:id) == []
      abort unless User.limit(0).pick(:id).nil?
      abort unless User.none.ids == []
      abort if defined?(PG) || defined?(Rails) || defined?(ActiveRecord) || defined?(Arel)
      forbidden = %r{/(pg|rails|active_record|active_model|active_support)(/|\.rb\z)}
      abort if $LOADED_FEATURES.any? { |path| forbidden.match?(path) }
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  context "with PostgreSQL" do
    before(:context) { TestSupport::TestDatabase.setup! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        connection.exec("BEGIN")
        TestSupport::Fixtures.seed!(connection)
        @adapter = ValueRecord::Adapter.from_connection(connection)
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    before do
      base = Class.new(ValueRecord::Record)
      base.adapter = @adapter
      stub_const("User", Class.new(base))
      stub_const("Company", Class.new(base))
      stub_const("Post", Class.new(base))
      User.belongs_to :company
      User.has_many :posts
    end

    def capture_select(&block)
      capture = @adapter.capture_queries(&block)
      expect(capture.events.map(&:category)).to eq([:select])
      capture
    end

    it "plucks frozen scalar values in order, including SQL NULL" do
      emails = capture_select { User.order(:id).pluck("email") }.result
      expect(emails).to eq(["sam@example.com", "alex@example.com", "lee@example.com", nil, "jo@example.com"])
      expect(emails).to be_frozen
      expect(emails).to all(be_frozen)
    end

    it "decodes duplicate columns by position and freezes each row" do
      rows = capture_select { User.order(:id).offset(3).pluck(:id, :email, :id) }.result
      expect(rows).to eq([[45, nil, 45], [46, "jo@example.com", 46]])
      expect(rows).to be_frozen
      expect(rows).to all(be_frozen)
      expect(rows.last[1]).to be_frozen
    end

    it "plucks all table columns by default and uses the result width for the return shape" do
      expected = TestSupport::Fixtures.data.fetch(:users).first.values
      rows = capture_select { User.select(:id).order(:id).limit(1).pluck }.result
      expect(rows).to eq([expected])
      expect(rows.first).to be_frozen

      expect(capture_select { User.joins(:company).order(:id).limit(1).pluck }.result).to eq([expected])
    end

    it "picks at most one row and distinguishes a NULL cell from a missing row" do
      scope = User.order(:id).offset(3).limit(2)
      capture = capture_select { scope.pick(:id, :email) }
      expect(capture.result).to eq([45, nil]).and be_frozen
      expect(capture.events.first.sql).to include("LIMIT 1 OFFSET 3")
      expect(scope.limit_value).to eq(2)
      expect(capture_select { scope.pick(:email) }.result).to be_nil
      expect(capture_select { User.pick(User.arel_table[:id].minimum) }.result).to eql(42)
      expect(capture_select { User.where(id: 0).pick(:id, :email) }.result).to be_nil
    end

    it "reads the resolved primary key and preserves join multiplicity and query clauses" do
      expect(capture_select { User.ids }.result).to match_array([42, 43, 44, 45, 46])
      scope = User.select(:email).joins(:posts).order(:id)
      expect(capture_select { scope.ids }.result).to eq([42, 42, 43, 44]).and be_frozen
      page = scope.where(active: true).distinct.offset(1)
      expect(capture_select { page.ids }.result).to eq([43])
      expect(capture_select { scope.limit(1).ids }.result).to eq([42])
      grouped = scope.group(:id).having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1))
      expect(capture_select { grouped.ids }.result).to eq([42])
    end

    it "skips both schema and application queries for none and limit zero" do
      queries = @adapter.count_queries(include_schema: true) do
        [User.none, User.limit(0)].each do |scope|
          expect(scope.pluck).to eq([]).and be_frozen
          expect(scope.pluck(:email)).to eq([]).and be_frozen
          expect(scope.pluck(:id, :email)).to eq([]).and be_frozen
          expect(scope.pick(:id)).to be_nil
          expect(scope.ids).to eq([]).and be_frozen
        end
      end
      expect(queries).to eq(0)
    end

    it "rejects explicitly keyless models without querying the schema" do
      queries = @adapter.count_queries(include_schema: true) do
        [nil, false].each do |key|
          User.primary_key = key
          [User.all, User.none, User.limit(0)].each do |scope|
            expect { scope.ids }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          end
        end
      end
      expect(queries).to eq(0)
    end

    it "validates every argument before querying or returning an empty result" do
      raw = ValueRecord::Arel.sql("email")
      invalid = ["id, email", "id; DROP TABLE users", "public.users.id", "", raw, nil, 1, [:id], {id: :key},
        User.arel_table[:id].as("bad alias"), ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [raw])]
      queries = @adapter.count_queries(include_schema: true) do
        [User.all, User.none, User.limit(0)].each do |scope|
          expect { scope.pick }.to raise_error(ArgumentError)
          invalid.each do |argument|
            expect { scope.pluck(:id, argument) }.to raise_error(ArgumentError)
            expect { scope.pick(argument) }.to raise_error(ArgumentError)
          end
        end
      end
      expect(queries).to eq(0)
    end

    it "returns frozen empty results without resolving codecs when no rows match" do
      scope = User.where(id: 0)
      expect(capture_select { scope.pluck(:id) }.result).to eq([]).and be_frozen
      expect(capture_select { scope.pluck(:id, :email) }.result).to eq([]).and be_frozen
      expect(capture_select { scope.ids }.result).to eq([]).and be_frozen
      expect(capture_select { scope.pick(:email) }.result).to be_nil
      expect(capture_select { scope.pluck(ValueRecord::SqlExpression.new("id::oid")) }.result).to eq([]).and be_frozen
    end

    it "uses column metadata for aliases and a one-column default projection when only the type name is registered" do
      @adapter.execute("CREATE TYPE pluck_color AS ENUM ('red')")
      @adapter.execute("CREATE TABLE paints (color pluck_color)")
      @adapter.execute("INSERT INTO paints VALUES ('red')")
      paint = Class.new(User.superclass)
      paint.table_name = "paints"
      paint.type_registry = User.type_registry.register(codec: ValueRecord::Types::TextCodec.new(:pluck_color))

      expect(capture_select { paint.pick(paint.arel_table[:color].as(:shade)) }.result).to eq("red")
      expect(capture_select { paint.pluck }.result).to eq(["red"])
    end

    it "reads a UUID primary key and deeply frozen PostgreSQL values" do
      @adapter.execute(<<~SQL)
        CREATE TABLE samples (
          token uuid PRIMARY KEY, price numeric, quantity integer, available boolean,
          measured_at timestamptz, details jsonb, tags text[], description text
        )
      SQL
      token = "231c8a56-3181-4a45-b8bf-94879f75ed4a"
      @adapter.execute(<<~SQL, [token])
        INSERT INTO samples VALUES (
          $1, 123.45, 3, false, '2025-01-01 07:00:00-05',
          '{"nested": ["blue", null]}', ARRAY['a,b', NULL], NULL
        )
      SQL
      sample = Class.new(User.superclass)
      sample.table_name = "samples"
      columns = %i[token price quantity available measured_at details tags description]
      expected = [token, BigDecimal("123.45"), 3, false, Time.utc(2025, 1, 1, 12),
        {"nested" => ["blue", nil]}, ["a,b", nil], nil]

      rows = capture_select { sample.pluck(*columns) }.result
      expect(rows).to eq([expected]).and be_frozen
      row = capture_select { sample.pick(*columns) }.result
      expect(row).to eq(expected)
      [row, rows.first].each do |values|
        expect(values).to be_frozen
        expect(values).to all(be_frozen)
        expect(values[1]).to be_a(BigDecimal)
        expect(values[2]).to be_an(Integer)
        expect(values[4]).to be_utc
        expect(values[5]["nested"]).to be_frozen.and all(be_frozen)
        expect(values[6]).to all(be_frozen)
      end
      expect(capture_select { sample.ids }.result).to eq([token]).and be_frozen.and all(be_frozen)
    end

    it "replaces the select list without changing the original scope or preloading associations" do
      scope = User.select(:first_name).includes(:company).preload(:company).order(:id)
      original_sql = scope.to_sql
      capture = capture_select { scope.pluck(:id) }
      expect(capture.events.first.sql).to eq('SELECT "users"."id" FROM "users" ORDER BY "users"."id" ASC')
      expect(capture.result).to eq([42, 43, 44, 45, 46])
      expect(capture_select { scope.pick(:first_name) }.result).to eq("Sam").and be_frozen
      expect(capture_select { scope.ids }.result).to eq(capture.result)
      expect(scope.to_sql).to eq(original_sql)
      expect(scope.select_values).to eq([User.arel_table[:first_name]])
    end

    it "reads joined attributes by position, even when labels match or the join has no match" do
      company = Company.arel_table
      scope = User.order(:id).offset(3)
      expect(capture_select { scope.joins(:company).pluck(:id, company[:name]) }.result).to eq([[45, "Oak Studio"]])
      rows = capture_select { scope.left_joins(:company).pluck(:id, company[:id], company[:name]) }.result
      expect(rows).to eq([[45, 2, "Oak Studio"], [46, nil, nil]])
    end

    it "binds expressions in select order before WHERE and decodes aliases by result type" do
      lower = ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [User.arel_table[:first_name]])
      sum = ValueRecord::SqlExpression.new("lock_version + ?", 10)
      fallback = ValueRecord::SqlExpression.new("COALESCE(email, :missing)", missing: "unknown")
      scope = User.select(ValueRecord::SqlExpression.new("?::text", "discarded")).where(id: 45)
      capture = capture_select { scope.pluck(lower.as(:id), sum, fallback) }
      expect(capture.result).to eq([["ari", 11, "unknown"]])
      expect(capture.events.first.bind_count).to eq(3)
      expect(capture.events.first.sql).to include('lock_version + $1, COALESCE(email, $2) FROM "users" WHERE "users"."id" = $3')
    end

    it "bypasses record, projection, and row mapper construction for all three methods" do
      expect(ValueRecord::RowMapper).not_to receive(:new)
      expect(ValueRecord::Projection).not_to receive(:new)
      [ValueRecord::Record, User].each do |model|
        expect(model).not_to receive(:new)
        expect(model).not_to receive(:from_read_row)
      end

      scope = User.where(id: 42)
      expect(capture_select { scope.pluck }.result.size).to eq(1)
      expect(capture_select { scope.pluck(:email) }.result).to eq(["sam@example.com"])
      expect(capture_select { scope.pick(:id, :email) }.result).to eq([42, "sam@example.com"])
      expect(capture_select { scope.ids }.result).to eq([42])
    end

    it "keeps distinct, grouping and having when plucking columns and aggregates" do
      distinct = User.select(:id).distinct.order(:company_id)
      expect(capture_select { distinct.pluck(:company_id) }.result).to eq([1, 2, nil])
      groups = User.group(:company_id).having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1)).order(:company_id)
      rows = capture_select { groups.pluck(:company_id, User.arel_table[:id].count) }.result
      expect(rows).to eq([[1, 2], [2, 2]])
    end
  end
end
