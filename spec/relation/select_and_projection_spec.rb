# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/sql_expression"

RSpec.describe ValueRecord::Relation, "select, aliases, and projections" do
  def build_model(table, adapter: nil, class_name: nil)
    klass = Class.new(ValueRecord::Record) do
      extend ValueRecord::Persistence
      extend ValueRecord::Querying
    end
    if class_name
      klass.define_singleton_method(:name) { class_name }
    end
    klass.table_name = table
    klass.adapter = adapter
    klass
  end

  def with_seeded_adapter
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("BEGIN")
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield adapter
    ensure
      connection.exec("ROLLBACK")
    end
  end

  context "with PostgreSQL" do
    before(:context) { TestSupport::TestDatabase.setup! }
    after(:context) { TestSupport::TestDatabase.reset! }

    it "keeps the default complete entity path unchanged and maps partial select to frozen Projections" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        user_class.table_metadata

        full_relation = user_class.order(:id).limit(1)
        expect(full_relation.to_sql).to eq('SELECT "users".* FROM "users" ORDER BY "users"."id" ASC LIMIT 1')
        full_user = full_relation.to_a.first
        expect(full_user).to be_instance_of(user_class).and be_frozen
        expect(full_user).to be_persisted
        expect(full_user.id).to eq(42)
        expect(full_user.first_name).to eq("Sam")

        partial_relation = user_class.select(:id, "email").order(:id)
        expect(partial_relation).to be_frozen
        expect(partial_relation.select_values).to be_frozen.and all(be_frozen)
        expect(partial_relation.to_sql).to eq(
          'SELECT "users"."id", "users"."email" FROM "users" ORDER BY "users"."id" ASC'
        )

        rows = partial_relation.to_a
        expect(rows).to be_frozen
        expect(rows.size).to eq(5)
        expect(rows).to all(be_instance_of(ValueRecord::Projection).and(be_frozen))

        sam = rows.first
        expect(sam.id).to eq(42)
        expect(sam[:email]).to eq("sam@example.com")
        expect(sam.to_h).to eq(id: 42, email: "sam@example.com")

        # Ari Patel (id 45) has SQL NULL for email; first_name was omitted.
        ari = rows.find { |row| row.id == 45 }
        expect(ari.key?(:email)).to be(true)
        expect(ari.email).to be_nil
        expect(ari[:email]).to be_nil
        expect(ari.fetch(:email, "fallback")).to be_nil

        expect(ari.key?(:first_name)).to be(false)
        expect(ari).not_to respond_to(:first_name)
        expect { ari.first_name }.to raise_error(NoMethodError)
        expect { ari.fetch(:first_name) }.to raise_error(KeyError)

        # Attempting to persist a Projection raises TypeError with 0 SQL.
        queries = adapter.count_queries(include_schema: true) do
          expect { user_class.update!(sam) }.to raise_error(TypeError)
        end
        expect(queries).to eq(0)
      end
    end

    it "chains select, replaces or clears projections with reselect, and returns Records when all columns are selected" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        columns = user_class.table_metadata.column_names

        chained = user_class.select(:id).select(:email).order(:id)
        expect(chained.to_sql).to eq(
          'SELECT "users"."id", "users"."email" FROM "users" ORDER BY "users"."id" ASC'
        )
        expect(chained.inspect).to include("select=2")
        expect(chained.first.to_h).to eq(id: 42, email: "sam@example.com")

        replaced = chained.reselect(:first_name)
        expect(replaced.to_sql).to eq(
          'SELECT "users"."first_name" FROM "users" ORDER BY "users"."id" ASC'
        )
        expect(replaced.first).to be_instance_of(ValueRecord::Projection)
        expect(replaced.first.to_h).to eq(first_name: "Sam")

        restored = replaced.reselect
        expect(restored.select_values).to eq([])
        expect(restored.to_sql).to eq('SELECT "users".* FROM "users" ORDER BY "users"."id" ASC')
        expect(restored.first).to be_instance_of(user_class).and be_persisted
        expect(restored.first.id).to eq(42)

        expect(user_class.reselect(:id).to_sql).to eq('SELECT "users"."id" FROM "users"')
        expect(chained.reselect({})).to eq(user_class.order(:id))

        all_columns = user_class.select(*columns.reverse).order(:id)
        expect(all_columns.select_values.size).to eq(columns.size)
        first_full = all_columns.first
        expect(first_full).to be_instance_of(user_class).and be_frozen.and be_persisted
        expect(first_full.members).to eq(columns)
        expect(first_full.to_h).to eql(TestSupport::Fixtures.data.fetch(:users).first)
      end
    end

    it "supports aliased columns, Arel attributes and functions, and bound SqlExpression alongside where binds" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        table = user_class.arel_table

        aliased = user_class.select(id: :user_id, email: :contact).select({"first_name" => "given_name"}).order(:id)
        expect(aliased.to_sql).to eq(
          'SELECT "users"."id" AS "user_id", "users"."email" AS "contact", ' \
          '"users"."first_name" AS "given_name" FROM "users" ORDER BY "users"."id" ASC'
        )
        first_alias = aliased.first
        expect(first_alias).to be_instance_of(ValueRecord::Projection).and be_frozen
        expect(first_alias.to_h).to eq(user_id: 42, contact: "sam@example.com", given_name: "Sam")
        expect(first_alias.user_id).to eq(42)
        expect(first_alias.contact).to eq("sam@example.com")
        expect(first_alias.given_name).to eq("Sam")

        # Arel Attribute#as produces the same quoted alias representation.
        arel_aliased = user_class.select(table[:id].as("user_id"), table[:email].as(:contact)).order(:id)
        expect(arel_aliased.to_sql).to eq(
          'SELECT "users"."id" AS "user_id", "users"."email" AS "contact" FROM "users" ORDER BY "users"."id" ASC'
        )
        expect(arel_aliased).to eq(user_class.select(id: :user_id, email: :contact).order(:id))
        expect(arel_aliased.first.to_h).to eq(user_id: 42, contact: "sam@example.com")

        # NamedFunction + deep freezing isolation from mutable input strings.
        func_name = +"LOWER"
        col_name = +"first_name"
        fn = ValueRecord::Arel::Nodes::NamedFunction.new(func_name, [table[col_name]]).as(:lower_name)
        fn_relation = user_class.select(:id, fn).order(:id)
        func_name.clear
        col_name.clear
        expect(fn_relation.to_sql).to eq(
          'SELECT "users"."id", LOWER("users"."first_name") AS "lower_name" FROM "users" ORDER BY "users"."id" ASC'
        )
        expect(fn_relation.select_values.last.left.name).to be_frozen
        expect(fn_relation.select_values.last.left.expressions).to be_frozen
        expect(fn_relation.first.to_h).to eq(id: 42, lower_name: "sam")

        # Bound SqlExpression in SELECT with sequential $1..$N binds across SELECT + WHERE.
        expr = ValueRecord::SqlExpression.new("COALESCE(bio, ?) AS summary", "none")
        bound_relation = user_class.select(:id, expr).where(active: true).order(:id)
        expect(bound_relation.to_sql).to eq(
          'SELECT "users"."id", COALESCE(bio, $1) AS summary FROM "users" ' \
          'WHERE "users"."active" = $2 ORDER BY "users"."id" ASC'
        )
        expect(bound_relation.compiled_query.binds).to eq(["none", "t"])
        expect(bound_relation.to_a.map(&:to_h)).to eq([
          {id: 42, summary: "Editor"},
          {id: 43, summary: "none"},
          {id: 45, summary: "Illustrator"},
          {id: 46, summary: "none"}
        ])

        # SqlExpression aliased via #as.
        as_expr = ValueRecord::SqlExpression.new("LOWER(first_name)").as(:lower_first)
        expect(user_class.select(:id, as_expr).where(id: 42).first.to_h).to eq(id: 42, lower_first: "sam")

        # table[Arel.star] alongside an extra computed column returns a Projection.
        extra = user_class.select(table[ValueRecord::Arel.star], ValueRecord::SqlExpression.new("COUNT(*) OVER () AS total")).order(:id)
        extra_row = extra.first
        expect(extra_row).to be_instance_of(ValueRecord::Projection).and be_frozen
        expect(extra_row.id).to eq(42)
        expect(extra_row.total).to eq(5)
      end
    end

    it "raises DuplicateColumnError on duplicate result labels" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")

        expect { user_class.select(:id, :id).to_a }
          .to raise_error(ValueRecord::DuplicateColumnError, /id/)
        expect { user_class.select(:id, email: :id).to_a }
          .to raise_error(ValueRecord::DuplicateColumnError, /id/)
      end
    end

    it "supports block-form select returning a frozen Array and rejects conflicting args or empty select" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        user_class.table_metadata

        even_users = user_class.order(:id).select { |u| u.id.even? }
        expect(even_users).to be_frozen
        expect(even_users).to all(be_instance_of(user_class).and(be_frozen))
        expect(even_users.map(&:id)).to eq([42, 44, 46])

        # Class-level User.select { ... } delegates block through Querying.
        active_users = user_class.select(&:active)
        expect(active_users).to be_frozen
        expect(active_users.map(&:id).sort).to eq([42, 43, 45, 46])

        # Block form on none runs 0 SQL.
        none_queries = adapter.count_queries(include_schema: true) do
          result = user_class.none.select { |_u| true }
          expect(result).to eq([]).and be_frozen
        end
        expect(none_queries).to eq(0)

        # Invalid combinations raise ArgumentError with 0 SQL.
        invalid_queries = adapter.count_queries(include_schema: true) do
          expect { user_class.select }.to raise_error(ArgumentError)
          expect { user_class.select({}) }.to raise_error(ArgumentError)
          expect { user_class.select(:id) { |_u| true } }.to raise_error(ArgumentError)
          expect { user_class.select(id: :user_id) { |_u| true } }.to raise_error(ArgumentError)
          expect { user_class.reselect { |_u| true } }.to raise_error(ArgumentError)
          expect { user_class.reselect(:id) { |_u| true } }.to raise_error(ArgumentError)
        end
        expect(invalid_queries).to eq(0)
      end
    end

    it "rejects raw SQL strings, SqlLiteral, and unsafe aliases with ArgumentError and zero SQL" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        user_class.table_metadata
        table = user_class.arel_table
        literal = ValueRecord::Arel.sql("id")

        invalid_inputs = [
          "id, email",
          "id AS x",
          "id; DROP TABLE users",
          "1; DROP TABLE users",
          "LOWER(email)",
          "*",
          :*,
          "",
          :"",
          " ",
          "id\0",
          literal,
          literal.as("x"),
          table[literal],
          table[""],
          table["id\0"],
          table[:id].as("x; DROP TABLE users"),
          table[:id].as("x y"),
          table[:id].as(""),
          {id: "x; DROP TABLE users"},
          {id: "x y"},
          {id: ""},
          {id: literal},
          {literal => :x},
          {"id, email" => :x},
          {:* => :x},
          ValueRecord::Arel::Nodes::NamedFunction.new("LOWER; DROP TABLE users", [table[:id]]),
          ValueRecord::Arel::Nodes::NamedFunction.new("LOWER", [literal]),
          nil,
          123,
          [:id]
        ]

        queries = adapter.count_queries(include_schema: true) do
          invalid_inputs.each do |argument|
            expect { user_class.select(argument) }.to raise_error(ArgumentError), "expected select(#{argument.inspect}) to fail"
            expect { user_class.reselect(argument) }.to raise_error(ArgumentError), "expected reselect(#{argument.inspect}) to fail"
          end
        end
        expect(queries).to eq(0)
      end
    end

    it "integrates :select with unscope, except, merge, or, and" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        user_class.table_metadata

        scoped = user_class.where(active: true).select(:id, :email).order(:id)
        expect(scoped.first).to be_instance_of(ValueRecord::Projection)

        # unscope(:select) and except(:select) restore full Record loading.
        unscoped = scoped.unscope(:select)
        excepted = scoped.except(:select)
        expect(unscoped.select_values).to eq([])
        expect(excepted).to eq(unscoped)
        expect(unscoped.to_sql).to eq(
          'SELECT "users".* FROM "users" WHERE "users"."active" = $1 ORDER BY "users"."id" ASC'
        )
        expect(unscoped.first).to be_instance_of(user_class).and be_persisted
        expect { scoped.unscope(select: :id) }.to raise_error(ArgumentError)

        # merge preserves, adopts, and deduplicates select_values.
        preserved = scoped.merge(user_class.where(company_id: 1))
        expect(preserved.select_values).to eq(scoped.select_values)
        expect(preserved.to_a.map(&:to_h)).to eq([
          {id: 42, email: "sam@example.com"},
          {id: 43, email: "alex@example.com"}
        ])

        adopted = user_class.where(company_id: 1).order(:id).merge(user_class.select(:id, :first_name))
        expect(adopted.first.to_h).to eq(id: 42, first_name: "Sam")

        combined_select = user_class.select(:id, :email).merge(user_class.select(:email, :first_name)).order(:id)
        expect(combined_select.to_sql).to eq(
          'SELECT "users"."id", "users"."email", "users"."first_name" FROM "users" ORDER BY "users"."id" ASC'
        )
        expect(combined_select.first.to_h).to eq(id: 42, email: "sam@example.com", first_name: "Sam")

        # or and and enforce structural compatibility on :select.
        %i[or and].each do |operation|
          expect {
            user_class.select(:id).where(id: 42).public_send(operation, user_class.where(id: 43))
          }.to raise_error(ArgumentError, /:select/)
          expect {
            user_class.select(:id).where(id: 42).public_send(operation, user_class.select(:email).where(id: 43))
          }.to raise_error(ArgumentError, /:select/)
        end

        or_match = user_class.select(:id, :email).where(id: 42).or(user_class.select(:id, :email).where(id: 45)).order(:id)
        expect(or_match.to_a.map(&:to_h)).to eq([
          {id: 42, email: "sam@example.com"},
          {id: 45, email: nil}
        ])

        and_match = user_class.select(:id, :email).where(active: true).and(user_class.select(:id, :email).where(company_id: 1)).order(:id)
        expect(and_match.to_a.map(&:to_h)).to eq([
          {id: 42, email: "sam@example.com"},
          {id: 43, email: "alex@example.com"}
        ])
      end
    end

    it "supports single-column select subqueries in one query and rejects multi-column subqueries with zero SQL" do
      with_seeded_adapter do |adapter|
        user_class = build_model("users", adapter: adapter, class_name: "User")
        post_class = build_model("posts", adapter: adapter, class_name: "Post")
        user_class.table_metadata
        post_class.table_metadata

        subquery = user_class.where(active: true).select(:id)
        capture = adapter.capture_queries do
          post_class.where(user_id: subquery).order(:id).to_a
        end
        expect(capture.result.map(&:id)).to eq([1, 2, 3])
        expect(capture.application_events.map(&:sql)).to eq([
          'SELECT "posts".* FROM "posts" WHERE "posts"."user_id" IN ' \
          '(SELECT "users"."id" FROM "users" WHERE "users"."active" = $1) ORDER BY "posts"."id" ASC'
        ])

        multi_capture = adapter.capture_queries(include_schema: true) do
          expect {
            post_class.where(user_id: user_class.where(active: true).select(:id, :email))
          }.to raise_error(ArgumentError, /one column/)
        end
        expect(multi_capture.application_events).to be_empty
      end
    end
  end

  it "compiles select, aliases, SqlExpression, and reselect without pg, Rails, ActiveSupport, or Sequel", :isolation do
    script = <<~RUBY
      require "value_record"
      require "value_record/sql_expression"

      user = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying
        table_name "users"
      end

      expr = ValueRecord::SqlExpression.new("COALESCE(bio, ?) AS summary", "none")
      rel = user.select(:id, email: :contact).select(expr).where(active: true)
      puts rel.to_sql
      puts rel.reselect.to_sql
      abort "Unexpected dependency" if defined?(PG) || defined?(::Arel) || defined?(ActiveRecord) ||
        defined?(ActiveSupport) || defined?(Rails) || defined?(Sequel)
    RUBY

    Bundler.with_unbundled_env do
      out, err, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, err
      lines = out.lines(chomp: true)
      expect(lines).to eq([
        'SELECT "users"."id", "users"."email" AS "contact", COALESCE(bio, $1) AS summary ' \
        'FROM "users" WHERE "users"."active" = $2',
        'SELECT "users".* FROM "users" WHERE "users"."active" = $1'
      ])
    end
  end
end
