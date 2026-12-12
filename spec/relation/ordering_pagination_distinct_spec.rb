# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation, "ordering, pagination and distinct" do
  def model_for(table, adapter: nil)
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying

      self.table_name = table
      self.adapter = adapter
    end
  end

  let(:user) { model_for("users") }

  it "rejects raw SQL, invalid names and invalid directions for both order methods" do
    literal = ValueRecord::Arel.sql("id")
    invalid = [
      "id DESC", "id; DROP TABLE users", literal, literal.asc.nulls_last,
      {literal => :asc}, {id: ValueRecord::Arel.sql("asc")}, {id: :sideways}, {id: "ASC NULLS FIRST"},
      {id: nil}, {1 => :desc}, :"", {"" => :desc}, :*, user.arel_table[""].asc,
      {" " => :asc}, {"id\0" => :asc}, user.arel_table[literal].desc
    ]
    invalid.each do |argument|
      expect { user.order(argument) }.to raise_error(ArgumentError)
      expect { user.reorder(argument) }.to raise_error(ArgumentError)
    end
  end

  it "quotes column names and isolates reversed orders from mutable Arel input" do
    name = +'a"b'
    order = user.arel_table[name].desc.nulls_last
    reversed = user.order(order).reverse_order
    name.clear
    expect(reversed.to_sql).to end_with('ORDER BY "users"."a""b" ASC NULLS FIRST')
    expect(reversed.order_values.first.expr.expr.name).to be_frozen
  end

  it "rejects negative and non-integer page bounds" do
    [-1, "2", 1.5, true, false].each do |value|
      expect { user.offset(value) }.to raise_error(ArgumentError, /offset/)
      expect { user.limit(value) }.to raise_error(ArgumentError, /limit/)
    end
  end

  it "allows only booleans for distinct and reserves nil for an unset clause" do
    expect(user.all.distinct_value).to be_nil
    expect(user.distinct(true).distinct_value).to be(true)
    expect(user.distinct.distinct(false).distinct_value).to be(false)
    [nil, 1, "true", :yes].each do |value|
      expect { user.distinct(value) }.to raise_error(ArgumentError, /distinct/)
    end
    expect { user.all.state.with(distinct_value: 1) }.to raise_error(ArgumentError, /distinct/)
  end

  it "clears only the requested clauses with unscope and except" do
    base = user.where(active: true).order(:id).limit(2)
    paged = base.offset(1).distinct
    expect(paged.unscope(:offset, :distinct)).to eq(base)
    expect(paged.except(:offset, :distinct)).to eq(base)
    expect(paged.unscope(:offset, where: :active)).to eq(user.order(:id).limit(2).distinct)
    expect(paged.distinct(false).except(:distinct)).to eq(base.offset(1))
    expect(paged.except(:limit)).to eq(paged.limit(nil))
  end

  it "merges only explicit offset and distinct values, including zero and false" do
    base = user.offset(2).distinct
    expect(base.merge(user.where(active: true))).to eq(base.where(active: true))
    expect(base.merge(user.offset(0))).to eq(user.offset(0).distinct)
    expect(base.merge(user.distinct(false))).to eq(user.offset(2).distinct(false))
    expect(user.distinct(false).merge(base)).to eq(base)
    expect(base.merge(user.offset(5).distinct(false).unscope(:offset, :distinct))).to eq(base)
  end

  %i[or and].each do |operation|
    it "compares offset and effective distinct for ##{operation}" do
      base = user.offset(1)
      expect { base.public_send(operation, user.offset(2)) }.to raise_error(ArgumentError, /:offset/)
      expect { base.public_send(operation, base.distinct) }.to raise_error(ArgumentError, /:distinct/)
      expect { base.distinct.public_send(operation, base.distinct(false)) }.to raise_error(ArgumentError, /:distinct/)
      expect(base.public_send(operation, base.distinct(false))).to eq(base)
      expect(base.distinct.public_send(operation, base.distinct)).to eq(base.distinct)
    end
  end

  it "compiles an ordered distinct page without a database driver or Rails", :isolation do
    script = <<~RUBY
      require "value_record"
      user = Class.new(ValueRecord::Record) do
        extend ValueRecord::Querying
        table_name "users"
      end
      puts user.reorder(:id).reverse_order.offset(2).limit(1).distinct.to_sql
      abort "Unexpected dependency" if defined?(PG) || defined?(::Arel) || defined?(ActiveRecord) ||
        defined?(ActiveSupport) || defined?(Rails) || defined?(Sequel)
    RUBY

    Bundler.with_unbundled_env do
      out, err, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, err
      expect(out.chomp).to eq('SELECT DISTINCT "users".* FROM "users" ORDER BY "users"."id" DESC LIMIT 1 OFFSET 2')
    end
  end

  context "with PostgreSQL" do
    let(:names) do
      user.adapter.with_connection do |connection|
        connection.exec("CREATE VIEW user_names AS SELECT first_name FROM users")
      end
      model_for("user_names", adapter: user.adapter)
    end

    before(:context) { TestSupport::TestDatabase.setup! }
    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        connection.exec("BEGIN")
        TestSupport::Fixtures.seed!(connection)
        user.adapter = ValueRecord::Adapter.from_connection(connection)
        example.run
      ensure
        connection.exec("ROLLBACK")
      end
    end

    it "reverses each direction and NULL placement without changing term priority" do
      ordered = user.order(:company_id, id: :asc)
      expect(ordered.to_a.map(&:id)).to eq([42, 43, 44, 45, 46])
      expect(ordered.reverse_order.to_a.map(&:id)).to eq([46, 45, 44, 43, 42])

      explicit = user.order(user.arel_table[:company_id].asc.nulls_first, id: :desc)
      reversed = explicit.reverse_order
      expect(reversed.to_sql).to end_with('ORDER BY "users"."company_id" DESC NULLS LAST, "users"."id" ASC')
      expect(reversed.to_a.map(&:id)).to eq([44, 45, 42, 43, 46])
      expect(explicit.to_a.map(&:id)).to eq([46, 43, 42, 45, 44])
      expect(reversed.reverse_order).to eq(explicit)
      expect(reversed.order_values).to be_frozen.and all(be_frozen)
      expect(reversed.order_values.first.expr).to be_frozen
      expect(reversed.order_values.first.expr.expr).to be_frozen
    end

    it "defaults to the resolved primary key in descending order" do
      expect(user.reverse_order.to_a.map(&:id)).to eq([46, 45, 44, 43, 42])
      user.primary_key = :email
      expect(user.order(:id).reorder.reverse_order).to eq(user.order(email: :desc))
    end

    it "requires explicit order on a keyless view without issuing an application query" do
      queries = user.adapter.count_queries do
        expect { names.reverse_order }.to raise_error(ValueRecord::MissingPrimaryKeyError)
      end
      expect(queries).to eq(0)
      expect(names.order(:first_name).reverse_order.first.first_name).to eq("Sam")
    end

    it "paginates ordered rows and supports zero and cleared bounds" do
      page = user.order(:id).limit(2)
      expect(page.offset(0).to_sql).to end_with("LIMIT 2 OFFSET 0")
      expect(page.offset(0).to_a.map(&:id)).to eq([42, 43])
      expect(page.offset(2).to_a.map(&:id)).to eq([44, 45])
      expect(page.offset(4).to_a.map(&:id)).to eq([46])
      expect(page.offset(6).to_a).to be_empty
      expect(page.offset(1).limit(0).to_a).to be_empty
      expect(page.offset(2).offset(nil)).to eq(page)
      expect(page.offset(2).limit(nil).to_sql).to end_with('"users"."id" ASC OFFSET 2')
    end

    it "preserves offset and the smaller limit for first and first(n)" do
      rows = user.offset(2).order(:id)
      expect(rows.first.id).to eq(44)
      expect(rows.first(2).map(&:id)).to eq([44, 45])
      expect(rows.limit(1).first(2).map(&:id)).to eq([44])
      expect(rows.limit(0).first).to be_nil
      expect(user.offset(2).first!.id).to eq(44)
    end

    it "removes duplicate rows before pagination and restores them with distinct(false)" do
      expect(user.distinct.to_sql).to eq('SELECT DISTINCT "users".* FROM "users"')
      expect(user.distinct(false).to_sql).to eq('SELECT "users".* FROM "users"')
      unique = names.order(:first_name).distinct
      expect(unique.to_a.map(&:first_name)).to eq(%w[Alex Ari Jo Sam])
      expect(unique.offset(1).limit(2).to_a.map(&:first_name)).to eq(%w[Ari Jo])
      expect(unique.distinct(false).to_a.map(&:first_name)).to eq(%w[Alex Alex Ari Jo Sam])
    end

    it "breaks ties with appended terms and replaces or clears the entire order" do
      ordered = user.order(:first_name).order("id" => "dEsC")
      expect(ordered.to_a.map(&:id)).to eq([44, 43, 45, 46, 42])
      expect(ordered.reorder(id: :AsC).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])
      expect(ordered.reorder).to eq(user.all)
      expect(ordered.reorder({})).to eq(user.all)
      expect(ordered).to eq(user.reorder(:first_name, id: :desc))
    end
  end
end
