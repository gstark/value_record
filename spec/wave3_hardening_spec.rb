# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Wave 3 council audit hardening regressions" do
  before(:context) { TestSupport::TestDatabase.setup! }

  def build_model(adapter, table_name, primary_key: :__default__, &block)
    klass = Class.new(ValueRecord::Record) do
      self.adapter = adapter
      self.table_name = table_name
      self.primary_key = primary_key unless primary_key == :__default__
    end
    klass.class_eval(&block) if block
    klass
  end

  def with_isolated_schema
    schema = "vr_w3_#{Process.pid}_#{rand(100_000..999_999)}"
    TestSupport::TestDatabase.with_connection do |conn|
      conn.exec("SET client_min_messages TO warning")
      conn.exec("CREATE SCHEMA #{conn.quote_ident(schema)}")
      conn.exec("SET search_path TO #{conn.quote_ident(schema)}, public")
      adapter = ValueRecord::Adapter.from_connection(conn)
      begin
        yield adapter, conn, schema
      ensure
        conn.exec("ROLLBACK") if conn.transaction_status != PG::PQTRANS_IDLE
        conn.exec("DROP SCHEMA IF EXISTS #{conn.quote_ident(schema)} CASCADE")
        adapter.close
      end
    end
  end

  it "preserves full char(N) and char(N)[] lengths on standalone named unique index upserts (P0 #1)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE bp_upsert (id BIGSERIAL PRIMARY KEY, code CHAR(5) NOT NULL, tags CHAR(5)[], label TEXT NOT NULL)")
      conn.exec("CREATE UNIQUE INDEX idx_bp_code ON bp_upsert (code)")
      model = build_model(adapter, :bp_upsert)

      model.upsert_all([{code: "US", tags: %w[hello world], label: "v1"}], unique_by: :idx_bp_code)
      row = conn.exec("SELECT code, tags, label FROM bp_upsert").first
      expect(row["code"]).to eq("US   ")
      expect(row["tags"]).to eq("{hello,world}")

      expect do
        model.upsert_all([{code: "TOOLONG", tags: %w[a], label: "v2"}], unique_by: :idx_bp_code)
      end.to raise_error(ValueRecord::StatementError)
    end
  end

  it "does not let a second adapter reaping an abandoned Fiber roll back the first adapter's live outer transaction (P0 #2)" do
    with_isolated_schema do |adapter1, conn|
      conn.exec("CREATE TABLE shared_conn_tx (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
      adapter2 = ValueRecord::Adapter.from_connection(conn)
      m1 = build_model(adapter1, :shared_conn_tx)
      m2 = build_model(adapter2, :shared_conn_tx)

      adapter1.transaction do
        m1.create!(label: "from_a1_before")

        # Under shared per-connection BorrowedLock + strict Fiber isolation, a child Fiber
        # using a second adapter on the same PG::Connection is rejected immediately rather
        # than entering concurrently or rolling back adapter1's live transaction.
        enum = Enumerator.new do |y|
          adapter2.provider.with_connection do
            y << :held_by_a2
          end
        end
        expect { enum.next }.to raise_error(ValueRecord::ConnectionError)

        # Same-Fiber access via adapter2 still works cleanly inside adapter1's live transaction.
        m2.where(label: "from_a1_before").count
        m1.create!(label: "from_a1_after")
      end

      expect(m1.order(:id).pluck(:label)).to eq(["from_a1_before", "from_a1_after"])
    ensure
      adapter2&.close
    end
  end

  it "maintains symmetric Record/Projection eql?/hash for NaN/-NaN and 1D/2D jsonb[] and preserves WhereClause#or (P1 #3)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE eq_sym (id BIGSERIAL PRIMARY KEY, docs JSONB[], matrix JSONB[][], score DOUBLE PRECISION)")
      conn.exec("INSERT INTO eq_sym (docs, matrix, score) VALUES ('{\"[1]\"}'::jsonb[], '{}'::jsonb[][], 'NaN'::double precision)")
      conn.exec("INSERT INTO eq_sym (docs, matrix, score) VALUES ('{{1}}'::jsonb[], '{}'::jsonb[][], 'NaN'::double precision)")
      model = build_model(adapter, :eq_sym)

      r1, r2 = model.order(:id).to_a
      expect(r1.eql?(r2)).to be(false)
      expect(r2.eql?(r1)).to be(false)
      expect(r1.matrix).to eq([])
      expect(model.type_registry.for_column(model.table_metadata.column(:matrix)).cast([])).to eql([])

      # Negative vs positive NaN have identical hash and symmetric eql?
      rec_pos = model.new(id: 10, docs: [], matrix: [], score: Float::NAN)
      rec_neg = model.new(id: 10, docs: [], matrix: [], score: -Float::NAN)
      expect(rec_pos).to eql(rec_neg)
      expect(rec_neg).to eql(rec_pos)
      expect(rec_pos.hash).to eq(rec_neg.hash)

      p1 = ValueRecord::Projection.new(score: Float::NAN)
      p2 = ValueRecord::Projection.new(score: -Float::NAN)
      expect(p1).to eql(p2)
      expect(p1.hash).to eq(p2.hash)

      # WhereClause#or preserves both 1D and 2D predicates in either operand order
      rel1 = model.where(docs: r1.docs)
      rel2 = model.where(docs: r2.docs)
      expect(rel1.or(rel2).order(:id).pluck(:id)).to eq([r1.id, r2.id])
      expect(rel2.or(rel1).order(:id).pluck(:id)).to eq([r1.id, r2.id])
    end
  end

  it "detects duplicate numeric conflict keys with negative scale NUMERIC(10, -2) (P1 #4)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE neg_scale (id BIGSERIAL PRIMARY KEY, k NUMERIC(10, -2) NOT NULL UNIQUE, v TEXT NOT NULL)")
      model = build_model(adapter, :neg_scale)

      expect do
        model.upsert_all([{k: BigDecimal(101), v: "a"}, {k: BigDecimal(149), v: "b"}], unique_by: :k, batch_size: 1)
      end.to raise_error(ArgumentError)
      expect do
        model.upsert_all([{k: BigDecimal(-150), v: "a"}, {k: BigDecimal(-151), v: "b"}], unique_by: :k, batch_size: 1)
      end.to raise_error(ArgumentError)
    end
  end

  it "protects updatable views with non-unique custom primary keys from multi-row corruption (P1 #5)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE view_base (id BIGSERIAL PRIMARY KEY, email TEXT NOT NULL, label TEXT NOT NULL)")
      conn.exec("INSERT INTO view_base (email, label) VALUES ('dup@x.com', 'r1'), ('dup@x.com', 'r2')")
      conn.exec("CREATE VIEW dup_view AS SELECT id, email, label FROM view_base")
      model = build_model(adapter, :dup_view, primary_key: :email)

      expect { model.update!("dup@x.com", label: "corrupted") }.to raise_error(ValueRecord::Error)
      expect { model.delete!("dup@x.com") }.to raise_error(ValueRecord::Error)
      expect(conn.exec("SELECT label FROM view_base ORDER BY id").column_values(0)).to eq(["r1", "r2"])
    end
  end

  it "normalizes non-UTC Time binds to UTC in SqlExpression for timestamp without time zone (P1 #6)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE ts_cmp (id BIGSERIAL PRIMARY KEY, at_ts TIMESTAMP WITHOUT TIME ZONE NOT NULL)")
      model = build_model(adapter, :ts_cmp)
      local_time = Time.new(2026, 12, 12, 15, 0, 0, "-08:00")
      model.create!(at_ts: local_time)

      expect(model.where(at_ts: local_time).count).to eq(1)
      expect(model.where(ValueRecord::SqlExpression.new("at_ts = ?", local_time)).count).to eq(1)
    end
  end

  it "prevents forked child from returning parent's pooled socket or rolling back parent's transaction (P1 #8)" do
    skip "Process.fork is unavailable" unless Process.respond_to?(:fork)

    config = ValueRecord::Config.new(**TestSupport::TestDatabase.send(:connection_options), pool_size: 2, checkout_timeout: 2)
    adapter = ValueRecord::Adapter.new(ValueRecord::ConnectionProvider.from_config(config))
    schema = "vr_w3_fork_#{Process.pid}_#{rand(100_000..999_999)}"
    adapter.execute("CREATE SCHEMA #{schema}")
    adapter.execute("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
    model = build_model(adapter, "#{schema}.items")

    adapter.transaction do
      model.create!(label: "parent_row")
      pid = Process.fork do
        # Even if child inspects pool stats or raises Rollback inside parent's tx, parent's socket is untouched.
        adapter.provider.instance_variable_get(:@pool).stats
        raise ValueRecord::Rollback
      ensure
        exit!(0)
      end
      Process.wait(pid)
      model.create!(label: "parent_row_2")
    end

    expect(model.order(:id).pluck(:label)).to eq(["parent_row", "parent_row_2"])
  ensure
    adapter&.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    adapter&.close
  end

  it "honors explicit table_name on association declarations during Preloader (P1 #9) and aliases cross-schema joins (P1 #10)" do
    with_isolated_schema do |adapter, conn, schema|
      schema2 = "#{schema}_b"
      conn.exec("CREATE SCHEMA #{conn.quote_ident(schema2)}")
      begin
        conn.exec("CREATE TABLE #{conn.quote_ident(schema)}.items (id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL)")
        conn.exec("CREATE TABLE #{conn.quote_ident(schema2)}.items (id BIGSERIAL PRIMARY KEY, parent_id BIGINT NOT NULL, note TEXT NOT NULL)")
        conn.exec("INSERT INTO #{conn.quote_ident(schema)}.items (id, name) VALUES (1, 'root')")
        conn.exec("INSERT INTO #{conn.quote_ident(schema2)}.items (parent_id, note) VALUES (1, 'child_in_s2')")

        stub_const("W3ChildItem", build_model(adapter, "#{schema}.items"))
        parent_model = build_model(adapter, "#{schema}.items") do
          has_many :archived_items, class_name: "W3ChildItem", table_name: "#{schema2}.items", foreign_key: :parent_id
        end

        expect(parent_model.joins(:archived_items).count).to eq(1)
        preloaded = parent_model.includes(:archived_items).first
        expect(preloaded.association(:archived_items).map(&:note)).to eq(["child_in_s2"])
      ensure
        conn.exec("DROP SCHEMA IF EXISTS #{conn.quote_ident(schema2)} CASCADE")
      end
    end
  end

  it "compiles delete_all with HAVING COUNT(*) subqueries without binding '*' as $1 (P1 #11)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE grp_del (id BIGSERIAL PRIMARY KEY, grp INTEGER NOT NULL)")
      conn.exec("INSERT INTO grp_del (grp) VALUES (1), (1), (2)")
      model = build_model(adapter, :grp_del)

      sub = model.select(:grp).group(:grp).having(ValueRecord::Arel::Nodes::Count.new([ValueRecord::Arel.star]).gt(1))
      deleted = model.where(grp: sub).delete_all
      expect(deleted).to eq(2)
      expect(model.pluck(:grp)).to eq([2])
    end
  end

  it "reloads schema cache and codecs on update!(snapshot) after ALTER TABLE ADD COLUMN (P1 #12)" do
    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE upd_ddl (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
      model = build_model(adapter, :upd_ddl)
      rec = model.create!(label: "v1")

      conn.exec("ALTER TABLE upd_ddl ADD COLUMN count_val INTEGER NOT NULL DEFAULT 42")
      updated = model.update!(rec.with(label: "v2"))
      expect(updated.count_val).to eq(42)
      expect(updated.with(count_val: "99").count_val).to eq(99)
    end
  end

  it "enforces year 1..9999 after UTC normalization, inclusive infinity ranges, lexed bulk guards, NOT NULL batch keys, and single custom cast (P2 #15-#19)" do
    date_codec = ValueRecord::Types::DateCodec.new(:date)
    ts_codec = ValueRecord::Types::TimestampTzCodec.new(:timestamptz)
    expect { date_codec.cast("0000-01-01") }.to raise_error(ValueRecord::Types::CastError)
    expect { ts_codec.cast("0001-01-01T00:00:00+05:00") }.to raise_error(ValueRecord::Types::CastError)
    expect { ts_codec.cast("9999-12-31T23:59:59-05:00") }.to raise_error(ValueRecord::Types::CastError)

    with_isolated_schema do |adapter, conn|
      conn.exec("CREATE TABLE p2_t (id BIGSERIAL PRIMARY KEY, score DOUBLE PRECISION, code TEXT UNIQUE)")
      conn.exec("INSERT INTO p2_t (score, code) VALUES ('Infinity'::double precision, 'a'), ('-Infinity'::double precision, 'b'), (5.0, NULL)")
      model = build_model(adapter, :p2_t)

      expect(model.where(score: Float::INFINITY..Float::INFINITY).count).to eq(1)
      expect(model.where(score: -Float::INFINITY..-Float::INFINITY).count).to eq(1)

      [
        "code = '--' OR true",
        "(code = $$)$$ OR true)",
        "(code = E'\\')' OR true)",
        "/* /* ) */ */ true"
      ].each do |sql|
        expect { model.where(ValueRecord::SqlExpression.new(sql)).delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
      end

      nullable_pk_model = build_model(adapter, :p2_t, primary_key: :code)
      expect { nullable_pk_model.find_each(order: :desc).to_a }.to raise_error(ArgumentError, /NOT NULL/)

      plus_one_codec = Class.new(ValueRecord::Types::Codec) do
        def cast(v, field: nil) = v.nil? ? nil : Integer(v) + 1
        def serialize(v, field: nil) = cast(v, field:).to_s
        def deserialize(v, field: nil) = v.nil? ? nil : Integer(v)
      end.new(:int4)
      conn.exec("CREATE TABLE once_t (id BIGSERIAL PRIMARY KEY, n INTEGER NOT NULL)")
      once_model = build_model(adapter, :once_t) { attribute_types(n: plus_one_codec) }
      once_model.create!(n: 5)
      once_model.insert_all!([{n: 5}])
      expect(conn.exec("SELECT n FROM once_t ORDER BY id").column_values(0).map(&:to_i)).to eq([6, 6])
      expect(once_model.where(n: 5).count).to eq(2)
      once_model.where(id: 1).update_all(n: 10)
      expect(conn.exec("SELECT n FROM once_t WHERE id = 1").getvalue(0, 0).to_i).to eq(11)
    end
  end
end
