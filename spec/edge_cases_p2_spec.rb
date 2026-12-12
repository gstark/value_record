# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Savepoint resilience, LATIN1 encoding, composite-PK opt-in, merge/unscope parity, and infinity ranges (P2 #61-#62, #64-#67)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "rolls back an aborted savepoint and keeps the outer transaction healthy when an inner error was swallowed (P2 #61)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE sp_resilience (id serial PRIMARY KEY, label text NOT NULL)")

      adapter.transaction do
        adapter.execute("INSERT INTO sp_resilience (label) VALUES ($1)", ["outer_before"])

        expect do
          adapter.transaction(requires_new: true) do
            adapter.execute("INSERT INTO sp_resilience (label) VALUES ($1)", ["inner_rolled_back"])
            begin
              adapter.execute("SELECT 1 / 0")
            rescue ValueRecord::StatementError
              # Swallowing SQL error inside savepoint leaves PG in PQTRANS_INERROR
            end
          end
        end.to raise_error(ValueRecord::TransactionError, /savepoint was aborted/)

        # Outer transaction must remain usable and committable
        adapter.execute("INSERT INTO sp_resilience (label) VALUES ($1)", ["outer_after"])
      end

      labels = connection.exec("SELECT label FROM sp_resilience ORDER BY id").column_values(0)
      expect(labels).to eq(["outer_before", "outer_after"])
    end
  end

  it "forces UTF8 on pooled connections despite PGCLIENTENCODING=LATIN1 and transcodes/rejects cleanly on borrowed LATIN1 connections (P2 #62)" do
    previous = ENV["PGCLIENTENCODING"]
    ENV["PGCLIENTENCODING"] = "LATIN1"
    adapter = ValueRecord::Adapter.from_config(TestSupport::TestDatabase.send(:connection_options).merge(pool_size: 1))
    begin
      adapter.execute("CREATE TEMP TABLE utf8_pool_test (id serial PRIMARY KEY, name text)")
      model = Class.new(ValueRecord::Record) do
        table_name :utf8_pool_test
      end
      model.adapter = adapter

      created = model.create!(name: "日本語 café")
      expect(created.name).to eq("日本語 café")
      expect(created.name.encoding).to eq(Encoding::UTF_8)
    ensure
      adapter.close
      ENV["PGCLIENTENCODING"] = previous
    end

    # Borrowed LATIN1 connection: Latin-1 representable strings round-trip without mojibake; non-Latin-1 fails cleanly
    TestSupport::TestDatabase.with_connection do |connection|
      connection.exec("SET client_encoding TO LATIN1")
      connection.exec("CREATE TEMP TABLE latin1_borrowed_test (id serial PRIMARY KEY, name text)")
      borrowed = ValueRecord::Adapter.from_connection(connection)
      model = Class.new(ValueRecord::Record) do
        table_name :latin1_borrowed_test
      end
      model.adapter = borrowed

      created = model.create!(name: "café")
      expect(created.name).to eq("café")
      expect(created.name.encoding).to eq(Encoding::UTF_8)

      # Verify true UTF-8 bytes stored inside PostgreSQL (not mojibake)
      hex = connection.exec("SELECT encode(convert_to(name, 'UTF8'), 'hex') FROM latin1_borrowed_test").getvalue(0, 0)
      expect(hex).to eq("636166c3a9")

      expect { model.create!(name: "日本語") }.to raise_error(ValueRecord::StatementError, /client_encoding/)
    end
  end

  it "allows reading a composite-primary-key table when primary_key is explicitly set to false or nil (P2 #64)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE memberships (
          tenant_id integer NOT NULL,
          user_id integer NOT NULL,
          role text NOT NULL,
          PRIMARY KEY (tenant_id, user_id)
        );
        INSERT INTO memberships (tenant_id, user_id, role) VALUES (1, 10, 'owner'), (1, 20, 'member');
      SQL

      [false, nil].each do |pk_setting|
        model = Class.new(ValueRecord::Record) do
          table_name :memberships
          primary_key pk_setting
        end
        model.adapter = adapter

        rows = model.order(:user_id).to_a
        expect(rows.map(&:role)).to eq(%w[owner member])
        expect(model.primary_key).to be_nil
      end
    end
  end

  it "remaps colliding join aliases when merging two relations joining the same table via different associations (P2 #65)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE review_people (id serial PRIMARY KEY, name text NOT NULL);
        CREATE TEMP TABLE review_docs (id serial PRIMARY KEY, author_id integer NOT NULL, reviewer_id integer NOT NULL, title text NOT NULL);
        INSERT INTO review_people (id, name) VALUES (1, 'Alice'), (2, 'Bob'), (3, 'Cara');
        INSERT INTO review_docs (author_id, reviewer_id, title) VALUES
          (1, 2, 'Alice by Bob'),
          (1, 3, 'Alice by Cara'),
          (2, 1, 'Bob by Alice');
      SQL

      person_class = Class.new(ValueRecord::Record) do
        table_name :review_people
      end
      person_class.adapter = adapter
      stub_const("P2ReviewPerson", person_class)

      doc_class = Class.new(ValueRecord::Record) do
        table_name :review_docs
        belongs_to :author, class_name: "P2ReviewPerson", foreign_key: :author_id
        belongs_to :reviewer, class_name: "P2ReviewPerson", foreign_key: :reviewer_id
      end
      doc_class.adapter = adapter

      by_alice = doc_class.joins(:author).where(review_people: {name: "Alice"})
      reviewed_by_bob = doc_class.joins(:reviewer).where(review_people: {name: "Bob"})

      merged = by_alice.merge(reviewed_by_bob)
      expect(merged.to_a.map(&:title)).to eq(["Alice by Bob"])
    end
  end

  it "scopes unqualified unscope(where: :col) to the relation's own table and preserves joined table filters (P2 #66)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE unsc_parents (id serial PRIMARY KEY, status text NOT NULL);
        CREATE TEMP TABLE unsc_children (id serial PRIMARY KEY, parent_id integer NOT NULL, status text NOT NULL);
        INSERT INTO unsc_parents (id, status) VALUES (1, 'draft'), (2, 'published');
        INSERT INTO unsc_children (parent_id, status) VALUES (1, 'live'), (2, 'archived');
      SQL

      child_class = Class.new(ValueRecord::Record) do
        table_name :unsc_children
      end
      child_class.adapter = adapter
      stub_const("P2UnscChild", child_class)

      parent_class = Class.new(ValueRecord::Record) do
        table_name :unsc_parents
        has_many :children, class_name: "P2UnscChild", foreign_key: :parent_id
      end
      parent_class.adapter = adapter

      scoped = parent_class.joins(:children).where(status: "published").where(unsc_children: {status: "live"})
      expect(scoped.to_a).to be_empty

      unscoped = scoped.unscope(where: :status)
      expect(unscoped.to_a.map(&:id)).to eq([1])
      expect(unscoped.to_sql).to include('"unsc_children"."status"')
      expect(unscoped.to_sql).not_to include('"unsc_parents"."status"')
    end
  end

  it "excludes +Infinity and NaN for exclusive infinity ranges like -Float::INFINITY...Float::INFINITY (P2 #67)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE inf_scores (id serial PRIMARY KEY, score double precision);
        INSERT INTO inf_scores (score) VALUES (-'Infinity'::float8), (-1.5), (0.0), (42.5), ('Infinity'::float8), ('NaN'::float8);
      SQL

      model = Class.new(ValueRecord::Record) do
        table_name :inf_scores
      end
      model.adapter = adapter

      exclusive_all = model.where(score: -Float::INFINITY...Float::INFINITY).order(:id).to_a
      expect(exclusive_all.map(&:score)).to eq([-Float::INFINITY, -1.5, 0.0, 42.5])

      exclusive_lower = model.where(score: 0.0...Float::INFINITY).order(:id).to_a
      expect(exclusive_lower.map(&:score)).to eq([0.0, 42.5])

      # Inclusive -Float::INFINITY..Float::INFINITY still matches +Infinity
      inclusive_all = model.where(score: -Float::INFINITY..Float::INFINITY).order(:id).to_a
      expect(inclusive_all.map(&:score).count { |v| v == Float::INFINITY }).to eq(1)
    end
  end
end
