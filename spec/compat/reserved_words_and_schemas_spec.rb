# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

# Adapted from Active Record 8.1.4.1 reserved_word_test, adapters/postgresql/schema_test and insert_all_test.
RSpec.describe "PostgreSQL identifier and bulk write compatibility" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:cache) { ValueRecord::Schema::Cache.for_adapter(adapter) }

  before(:context) { TestSupport::TestDatabase.ensure_database! }

  before { connection.exec("BEGIN") }

  after do
    connection.exec("ROLLBACK")
    connection.close
  end

  def model(table)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = table
    klass.adapter = adapter
    klass.schema_cache = cache
    klass
  end

  describe "reserved identifiers" do
    before do
      connection.exec(<<~SQL)
        CREATE TABLE "group" (
          id serial PRIMARY KEY, "group" text, "order" integer, "select" text,
          "where" text, "having" integer, "limit" integer NOT NULL DEFAULT 0,
          "values" integer, "user" text UNIQUE, "distinct" boolean
        );
        CREATE TABLE "order" (
          id serial PRIMARY KEY, group_id integer REFERENCES "group", "values" integer
        );
      SQL
      stub_const("Group", model("group"))
      stub_const("Order", model("order"))
      Group.has_many :orders
      Order.belongs_to :group
    end

    it "filters, sorts and projects columns named after query methods" do
      first = Group.create!(order: 2, select: "B", where: "here", distinct: true)
      second = Group.create!(order: 1, select: "A", where: "there", distinct: false)
      expect(Group.find(first.id)).to eq(first)
      expect(Group.find_by!(where: "there")).to eq(second)
      expect(Group.where(distinct: true).pick(:select, :order)).to eq(["B", 2])
      expect(Group.where.not(where: "here").ids).to eq([second.id])

      ordered = Group.order(:order)
      expect(ordered.pluck(:select)).to eq(%w[A B])
      expect(ordered.reorder(select: :desc).ids).to eq([first.id, second.id])
      expect(ordered.reverse_order.pluck(:order)).to eq([2, 1])
      projection = ordered.select(:select, :where).first
      expect(projection).to be_a(ValueRecord::Projection)
      expect(projection.to_h).to eq(select: "A", where: "there")
    end

    it "groups and calculates on reserved columns" do
      Group.insert_all!([
        {group: "A", having: 1, values: 2},
        {group: "A", having: 1, values: 4},
        {group: "B", having: 2, values: 9}
      ])
      expect(Group.group(:group).having(Group.arel_table[:values].count.gt(1)).count).to eq("A" => 2)
      expect(Group.group(:having).sum(:values)).to eq(1 => 6, 2 => 9)
      expect(Group.minimum(:values)).to eq(2)
      expect(Group.maximum(:values)).to eq(9)
      expect(Group.average(:values)).to eq(5)
    end

    it "checks a reserved version column on snapshot updates, patches and deletes" do
      Group.optimistic_locking :limit
      row = Group.create!(order: 1)
      saved = Group.update!(row.with(order: 2))
      expect(saved).to have_attributes(order: 2, limit: 1)
      patched = Group.update!(row.id, order: 3)
      expect(patched).to have_attributes(order: 3, limit: 2)
      expect { Group.update!(saved.with(order: 4)) }.to raise_error(ValueRecord::StaleRecordError)
      expect { Group.delete!(saved) }.to raise_error(ValueRecord::StaleRecordError)
      expect(Group.delete!(patched)).not_to be_persisted
      expect(Group.count).to eq(0)
    end

    it "skips duplicates, upserts and mutates only matching rows" do
      Group.insert_all!([{user: "Ada", order: 1}])
      added = Group.insert_all([{user: "Ada", order: 2}, {user: "Ben", order: 3}], returning: [:user, :order])
      expect(added.rows).to eq([{user: "Ben", order: 3}])
      expect(Group.find_by!(user: "Ada").order).to eq(1)
      changed = Group.upsert_all([{user: "Ada", order: 4}], unique_by: :user, returning: :*)
      expect(changed.rows).to contain_exactly(have_attributes(user: "Ada", order: 4))
      expect(Group.where(user: "Ben").update_all(order: 5)).to eq(1)
      expect(Group.where(order: 4).delete_all).to eq(1)
      expect(Group.pluck(:user, :order)).to eq([["Ben", 5]])
    end

    it "joins, filters and preloads orders and their groups" do
      buyer = Group.create!(user: "Ada")
      other = Group.create!(user: "Ben")
      order = Order.create!(group_id: buyer.id, values: 10)
      expect(Group.joins(:orders).ids).to eq([buyer.id])
      expect(Group.left_joins(:orders).order(:id).ids).to eq([buyer.id, other.id])
      expect(Group.where.missing(:orders).ids).to eq([other.id])
      expect(Group.where.associated(:orders).ids).to eq([buyer.id])
      expect(Order.joins(:group).pluck(:values)).to eq([10])
      groups = Group.includes(:orders).order(:id).to_a
      expect(groups.map { |group| group.association(:orders) }).to eq([[order], []])
      expect(Order.preload(:group).first.association(:group)).to eq(buyer)
    end

    it "batches over a reserved primary key on the values table" do
      connection.exec('CREATE TABLE "values" ("as" serial PRIMARY KEY, "order" integer)')
      values = model("values")
      values.insert_all!([{order: 3}, {order: 1}, {order: 2}])
      expect(values.table_metadata.primary_key).to eq(:as)
      expect(values.find_each(batch_size: 2).map(&:order)).to eq([3, 1, 2])
      batches = values.find_in_batches(batch_size: 2, order: :desc)
      expect(batches.map { |batch| batch.map(&:as) }).to eq([[3, 2], [1]])
    end

    it "distinguishes the distinct table and column from SELECT DISTINCT" do
      connection.exec('CREATE TABLE "distinct" (id serial PRIMARY KEY, "distinct" text)')
      distinct = model("distinct")
      distinct.insert_all!([{distinct: "A"}, {distinct: "A"}, {distinct: "B"}])
      expect(distinct.distinct.order(:distinct).pluck(:distinct)).to eq(%w[A B])
      expect(distinct.distinct.count(:distinct)).to eq(2)
    end
  end

  describe "bulk writes" do
    let(:records) { model("select") }

    before do
      connection.exec(<<~SQL)
        CREATE TABLE "select" (
          id serial PRIMARY KEY, "user" text, "order" integer DEFAULT 7,
          "group" text, lock_version integer NOT NULL DEFAULT 0,
          CONSTRAINT "where" UNIQUE ("user"), UNIQUE ("group", "order")
        )
      SQL
    end

    [:insert_all, :insert_all!, :upsert_all].each do |operation|
      options = (operation == :upsert_all) ? {unique_by: :user} : {}

      it "matches #{operation} values by column name when key order changes" do
        rows = [{user: "Ada", order: 1}, {order: 2, user: "Ben"}]
        result = records.public_send(operation, rows, **options, returning: [:user, :order])
        expect(result.rows).to match_array(rows)
        expect(records.order(:user).pluck(:user, :order)).to eq([["Ada", 1], ["Ben", 2]])
      end

      it "rejects inconsistent #{operation} columns before writing any batch" do
        rows = [{user: "Ada"}, {user: "Ben", order: nil}]
        expect { records.public_send(operation, rows, **options, batch_size: 1) }
          .to raise_error(ArgumentError, /Inconsistent columns in row 2.*extra: \[:order\]/)
        expect(records.count).to eq(0)
      end
    end

    it "reports a duplicate reserved key on strict insert" do
      expect { records.insert_all!([{user: "Ada"}, {user: "Ada"}]) }
        .to raise_error(ValueRecord::UniqueViolation) { |error| expect(error.constraint_name).to eq("where") }
    end

    it "keeps NULL keys distinct for both duplicate skipping and conflict updates" do
      rows = [{user: nil, order: 1}, {user: nil, order: 2}]
      expect(records.insert_all(rows).count).to eq(2)
      expect(records.upsert_all(rows, unique_by: :user).count).to eq(2)
      expect(records.where(user: nil).order(:order).pluck(:order, :lock_version))
        .to eq([[1, 0], [1, 0], [2, 0], [2, 0]])
    end

    it "uses defaults for omitted columns and writes NULL for explicit nil" do
      records.insert_all([{user: "Ada"}, {user: "Ben"}])
      expect(records.pluck(:order)).to eq([7, 7])
      records.upsert_all([{user: "Ada", order: nil}, {user: "Cal", order: nil}], unique_by: :user)
      expect(records.order(:user).pluck(:user, :order)).to eq([["Ada", nil], ["Ben", 7], ["Cal", nil]])
    end

    it "finds a composite index with the conflict columns in reverse order" do
      original = records.create!(group: "A", order: 1, user: "Ada")
      records.upsert_all([{order: 1, group: "A", user: "Ben"}], unique_by: [:order, :group])
      expect(records.pluck(:id, :user)).to eq([[original.id, "Ben"]])
    end

    it "returns full records and increments only conflicting rows in a mixed upsert" do
      ada = records.create!(user: "Ada", order: 1, group: "A", lock_version: 4)
      ben = records.create!(user: "Ben", order: 2, group: "B")
      rows = [{user: "Ada", order: 3}, {order: 4, user: "Cal"}, {user: "Ben", order: 5}]
      result = records.upsert_all(rows, unique_by: :where, returning: :*)

      expect(result.count).to eq(3)
      expect(result.rows).to all(be_an_instance_of(records).and(be_persisted))
      expect(result.rows).to contain_exactly(
        have_attributes(id: ada.id, user: "Ada", order: 3, group: "A", lock_version: 5),
        have_attributes(id: ben.id, user: "Ben", order: 5, group: "B", lock_version: 1),
        have_attributes(user: "Cal", order: 4, group: nil, lock_version: 0)
      )
      expect(records.all.to_a).to match_array(result.rows)
    end
  end

  describe "schema resolution" do
    before do
      connection.exec(<<~SQL)
        CREATE SCHEMA billing;
        CREATE SCHEMA archive;
        CREATE TABLE billing.accounts (id serial PRIMARY KEY, name text NOT NULL);
        CREATE TABLE billing.invoices (
          id serial PRIMARY KEY, account_id integer REFERENCES billing.accounts,
          number text NOT NULL, amount integer, lock_version integer NOT NULL DEFAULT 0
        );
        CREATE TABLE archive.invoices (
          id serial PRIMARY KEY, account_id integer REFERENCES billing.accounts,
          reference text NOT NULL, amount integer, lock_version integer NOT NULL DEFAULT 0
        );
        CREATE UNIQUE INDEX invoice_key ON billing.invoices (number);
        CREATE UNIQUE INDEX invoice_key ON archive.invoices (reference);
      SQL
      stub_const("Account", model("billing.accounts"))
      stub_const("Invoice", model("billing.invoices"))
      stub_const("ArchivedInvoice", model("archive.invoices"))
      Account.has_many :invoices
      Account.has_many :archived_invoices, class_name: "ArchivedInvoice"
      Invoice.belongs_to :account
      ArchivedInvoice.belongs_to :account
    end

    it "finds an unqualified table in a later schema on the search path" do
      connection.exec("SET LOCAL search_path TO archive, billing")
      accounts = model("accounts")
      expect(accounts.table_metadata.qualified_name).to eq("billing.accounts")
      account = accounts.create!(name: "Ada")
      expect(accounts.where(name: "Ada").ids).to eq([account.id])
    end

    it "respects search path precedence, explicit schemas and hidden tables" do
      connection.exec("SET LOCAL search_path TO archive, billing")
      expect(cache.fetch("invoices").schema).to eq("archive")
      expect(cache.fetch("billing.invoices").schema).to eq("billing")
      connection.exec("SET LOCAL search_path TO billing, archive")
      expect(cache.reload("invoices").schema).to eq("billing")
      connection.exec("SET LOCAL search_path TO archive")
      expect { cache.fetch("accounts") }.to raise_error(ValueRecord::Schema::TableNotFoundError)
    end

    it "keeps metadata for identically named tables separate in a shared cache" do
      introspector = ValueRecord::Schema::Introspector.new(adapter)
      live = introspector.inspect_table("billing.invoices")
      archived = introspector.inspect_table("archive.invoices")
      expect(live.column_names).to eq(%i[id account_id number amount lock_version])
      expect(archived.column_names).to eq(%i[id account_id reference amount lock_version])
      expect(cache.fetch("billing.invoices")).to eq(live)
      expect(cache.fetch("archive.invoices")).to eq(archived)
      expect(cache.fetch("invoices", schema: "billing")).to equal(cache.fetch("billing.invoices"))
      cache.invalidate("billing.invoices")
      expect(cache.cached?("billing.invoices")).to be(false)
      expect(cache.cached?("archive.invoices")).to be(true)
    end

    it "quotes each table name component and escapes embedded quotes" do
      quoter = ValueRecord::Arel::Quoter.new
      expect(quoter.quote_table_name("billing.invoices")).to eq('"billing"."invoices"')
      expect(quoter.quote_table_name('blog"posts')).to eq('"blog""posts"')
      expect(quoter.quote_table_name('bill"ing.in"voices')).to eq('"bill""ing"."in""voices"')
    end

    it "scopes reads and snapshot writes to each qualified table" do
      live = Invoice.create!(number: "A", amount: 10)
      archived = ArchivedInvoice.create!(reference: "A", amount: 20)
      expect(live.id).to eq(archived.id)

      [[Invoice, live], [ArchivedInvoice, archived]].each do |klass, row|
        expect(klass.find(row.id)).to eq(row)
        klass.optimistic_locking true
        saved = klass.update!(row.with(amount: 30))
        expect(klass.where(id: row.id).pluck(:amount)).to eq([30])
        patched = klass.update!(saved.id, amount: 40)
        expect(patched).to have_attributes(amount: 40, lock_version: 2)
        expect(klass.delete!(patched)).not_to be_persisted
        expect(klass.count).to eq(0)
      end
    end

    it "resolves same-named unique indexes on different columns in each schema" do
      [[Invoice, :number], [ArchivedInvoice, :reference]].each do |klass, key|
        original = klass.insert_all!([{key => "A", :amount => 10}]).rows.first
        result = klass.upsert_all([{key => "A", :amount => 20}, {key => "B", :amount => 30}],
          unique_by: :invoice_key, returning: :*)
        expect(result.rows).to contain_exactly(
          have_attributes(id: original.fetch(:id), amount: 20, lock_version: 1),
          have_attributes(amount: 30, lock_version: 0)
        )
        expect(klass.where(key => "B").update_all(amount: 40)).to eq(1)
        expect(klass.order(key).pluck(key, :amount)).to eq([["A", 20], ["B", 40]])
        expect(klass.where(key => "A").delete_all).to eq(1)
        expect(klass.count).to eq(1)
      end
      expect(Invoice.pluck(:number)).to eq(["B"])
    end

    it "joins and preloads billing accounts from both invoice schemas" do
      account = Account.create!(name: "Ada")
      Account.create!(name: "Ben")
      Invoice.create!(account_id: account.id, number: "A")
      ArchivedInvoice.create!(account_id: account.id, reference: "B")
      [Invoice, ArchivedInvoice].each do |klass|
        expect(klass.joins(:account).pluck(Account.arel_table[:name])).to eq(["Ada"])
        expect(klass.includes(:account).first.association(:account)).to eq(account)
      end
      joined = Account.joins(:invoices, :archived_invoices)
      expect(joined.pluck(Invoice.arel_table[:number], ArchivedInvoice.arel_table[:reference])).to eq([["A", "B"]])
    end

    it "joins a qualified table twice through its inverse association" do
      account = Account.create!(name: "Ada")
      Invoice.create!(account_id: account.id, number: "A")
      Invoice.create!(account_id: account.id, number: "B")
      expect(Invoice.where(number: "A").joins(account: :invoices).pluck(:number)).to eq(%w[A A])
    end
  end
end
