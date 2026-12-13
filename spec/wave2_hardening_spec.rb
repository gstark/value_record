# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Wave 2 hardening regressions" do
  before(:context) { TestSupport::TestDatabase.setup! }

  def build_model(adapter, table_name, primary_key: :__default__, optimistic_locking: nil, &block)
    klass = Class.new(ValueRecord::Record) do
      self.adapter = adapter
      self.table_name = table_name
      self.primary_key = primary_key unless primary_key == :__default__
      self.optimistic_locking(optimistic_locking) unless optimistic_locking.nil?
    end
    klass.class_eval(&block) if block
    klass
  end

  def with_isolated_schema
    schema = "vr_w2_#{Process.pid}_#{rand(100_000..999_999)}"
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

  describe "Batch 1: concurrency, transactions, fibers, and prepared statements" do
    it "survives DEALLOCATE ALL + LRU prepared statement eviction inside an active transaction" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE prep_t (id BIGSERIAL PRIMARY KEY, val INTEGER NOT NULL)")
        conn.exec("INSERT INTO prep_t (val) VALUES (1), (2), (3)")
        small_adapter = ValueRecord::Adapter.from_connection(conn, prepared_statement_limit: 2)
        model = build_model(small_adapter, :prep_t)

        small_adapter.transaction do
          expect(model.where(val: 1).to_a.size).to eq(1)
          expect(model.where(id: 1, val: 1).to_a.size).to eq(1)
          conn.exec("DEALLOCATE ALL")
          # Trigger eviction of stale prepared statement names inside active tx without aborting it.
          expect(model.where(val: 2).limit(1).to_a.size).to eq(1)
          expect(model.where(val: 3).order(:id).to_a.size).to eq(1)
        end
      end
    end

    it "uses a savepoint when adapter.transaction runs inside a host-opened PG transaction" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE host_tx (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
        model = build_model(adapter, :host_tx)

        conn.exec("BEGIN")
        model.create!(label: "outer")
        expect do
          adapter.transaction do
            model.create!(label: "inner_rolled_back")
            raise ValueRecord::Rollback
          end
        end.not_to raise_error
        conn.exec("COMMIT")

        expect(model.order(:id).pluck(:label)).to eq(["outer"])
      end
    end

    it "supports Enumerator#next inside a pooled transaction and isolates sibling Fibers" do
      config = ValueRecord::Config.new(
        **TestSupport::TestDatabase.send(:connection_options),
        pool_size: 2,
        checkout_timeout: 2
      )
      adapter = ValueRecord::Adapter.new(ValueRecord::ConnectionProvider.from_config(config))
      schema = "vr_w2_fib_#{Process.pid}_#{rand(100_000..999_999)}"
      adapter.execute("CREATE SCHEMA #{schema}")
      adapter.execute("CREATE TABLE #{schema}.items (id BIGSERIAL PRIMARY KEY, val INTEGER NOT NULL)")
      adapter.execute("INSERT INTO #{schema}.items (val) VALUES (10), (20), (30)")
      model = build_model(adapter, "#{schema}.items")

      adapter.transaction do
        enum = model.find_each(batch_size: 1)
        expect(enum.next.val).to eq(10)
        expect(enum.next.val).to eq(20)
        expect(enum.next.val).to eq(30)
      end

      results = []
      f1 = Fiber.new do
        adapter.transaction do
          model.create!(val: 999)
          Fiber.yield :inside_f1
          raise ValueRecord::Rollback
        end
      end
      f2 = Fiber.new do
        results << model.where(val: 999).count
      end

      expect(f1.resume).to eq(:inside_f1)
      f2.resume
      f1.resume
      expect(results).to eq([0])
    ensure
      adapter&.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
      adapter&.close
    end

    it "avoids Schema::Cache self-deadlock on re-entrant subscriber and sanitizes deferred COMMIT constraint causes" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE reent_t (id BIGSERIAL PRIMARY KEY, token TEXT NOT NULL, CONSTRAINT uq_tok UNIQUE (token) DEFERRABLE INITIALLY DEFERRED)")
        conn.exec("INSERT INTO reent_t (token) VALUES ('TOP_SECRET_CANARY_999')")
        model = build_model(adapter, :reent_t)

        reentered = false
        sub = lambda do |event|
          if event.schema? && !reentered
            reentered = true
            model.schema_cache.fetch(:reent_t)
          end
        end
        adapter.subscribe(sub)
        expect(model.table_metadata.column_names).to eq(%i[id token])
        adapter.unsubscribe(sub)

        expect do
          adapter.transaction do
            model.create!(token: "TOP_SECRET_CANARY_999")
          end
        end.to raise_error(ValueRecord::ConstraintViolation) { |err|
          expect(err.message).not_to include("TOP_SECRET_CANARY_999")
          expect(err.cause).to be_nil
        }
      end
    end
  end

  describe "Batch 2: codecs, ValueFreezer, session settings, and precision" do
    it "preserves 1D jsonb[] containing equal-length arrays and supports 2D jsonb[][] predicates" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE j_arr (id BIGSERIAL PRIMARY KEY, docs JSONB[], matrix JSONB[][])")
        model = build_model(adapter, :j_arr)

        rec = model.create!(docs: [[1, 2], [3, 4]], matrix: [[{a: 1}, {a: 2}], [{a: 3}, {a: 4}]])
        ndims = conn.exec_params("SELECT array_ndims(docs), jsonb_typeof(docs[1]) FROM j_arr WHERE id = $1", [rec.id]).first
        expect(ndims["array_ndims"].to_i).to eq(1)
        expect(ndims["jsonb_typeof"]).to eq("array")

        reloaded = model.find(rec.id)
        expect(reloaded.docs).to eq([[1, 2], [3, 4]])
        expect(reloaded.matrix).to eq([[{"a" => 1}, {"a" => 2}], [{"a" => 3}, {"a" => 4}]])
        expect(model.where(matrix: reloaded.matrix).to_a.map(&:id)).to eq([rec.id])
      end
    end

    it "handles shared DAG references in O(N) time and rejects excessive nesting depth" do
      json_codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      node = {"leaf" => 1}
      25.times { node = {"l" => node, "r" => node} }
      expect(json_codec.cast(node)).to be_frozen

      deep = "x"
      300.times { deep = [deep] }
      expect { json_codec.cast(deep) }.to raise_error(ValueRecord::Types::CastError)

      float_codec = ValueRecord::Types::FloatCodec.new(:float8)
      expect { float_codec.cast("1." + ("0" * 500)) }.to raise_error(ValueRecord::Types::CastError)

      decimal_codec = ValueRecord::Types::DecimalCodec.new(:numeric)
      expect { decimal_codec.cast("1e-99999999999999999999") }.to raise_error(ValueRecord::Types::CastError)
    end

    it "parses German DateStyle dates/timestamps and preserves full float8 precision" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE fmt_t (id BIGSERIAL PRIMARY KEY, d DATE, ts TIMESTAMPTZ, f DOUBLE PRECISION)")
        conn.exec("INSERT INTO fmt_t (d, ts, f) VALUES ('2025-04-15', '2025-04-15 12:30:45+00', 0.12345678901234567)")
        conn.exec("SET DateStyle = 'German'")
        conn.exec("SET extra_float_digits = 0")

        fresh_adapter = ValueRecord::Adapter.from_connection(conn)
        model = build_model(fresh_adapter, :fmt_t)
        rec = model.first
        expect(rec.d).to eq(Date.new(2025, 4, 15))
        expect(rec.ts).to eq(Time.utc(2025, 4, 15, 12, 30, 45))
        expect(rec.f).to eq(0.12345678901234567)
      end
    end
  end

  describe "Batch 3: security, Kernel readers, Symbol table quoting, and bulk tautologies" do
    it "protects Record internals from Kernel-named columns and splits schema-qualified Symbol table names" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE k_cols (id BIGSERIAL PRIMARY KEY, raise INTEGER NOT NULL, fail TEXT NOT NULL)")
        conn.exec("INSERT INTO k_cols (raise, fail) VALUES (1, 'x')")
        model = build_model(adapter, :k_cols)
        rec = model.first

        expect { rec.with(id: rec.id + 1) }.to raise_error(ValueRecord::ImmutablePrimaryKeyError)
        expect { rec.with(nonexistent: 1) }.to raise_error(ArgumentError, /unknown attribute/)
        expect(rec.to_h[:raise]).to eq(1)

        quoter = ValueRecord::Arel::Quoter.new
        expect(quoter.quote_table_name(:"a.b")).to eq('"a"."b"')
        expect(quoter.quote_table_name("a.b")).to eq('"a"."b"')
      end
    end

    it "blocks inverted-range, none, self-equality, and SqlExpression('1=1') bulk delete tautologies" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE guard_t (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
        conn.exec("INSERT INTO guard_t (id, name) VALUES (1, 'a'), (2, 'b')")
        model = build_model(adapter, :guard_t)
        t = model.arel_table

        [
          model.where.not(id: 5..1),
          model.where.not(id: 5...1),
          model.where.not(id: model.none),
          model.where(t[:id].is_not_distinct_from(t[:id])),
          model.where(ValueRecord::SqlExpression.new("1=1"))
        ].each do |rel|
          expect { rel.delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
        end
        expect(model.count).to eq(2)
      end
    end
  end

  describe "Batch 4: persistence, Upserter targets, non-unique PKs, and DDL reload" do
    it "prevents multi-row corruption on non-unique custom primary_key overrides" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE dup_pk (id BIGSERIAL PRIMARY KEY, email TEXT NOT NULL, label TEXT NOT NULL)")
        conn.exec("INSERT INTO dup_pk (email, label) VALUES ('same@x.com', 'r1'), ('same@x.com', 'r2')")
        model = build_model(adapter, :dup_pk, primary_key: :email)

        snap = model.where(id: 1).first
        expect { model.update!(snap.with(label: "bad")) }.to raise_error(ValueRecord::Error)
        expect { model.update!("same@x.com", label: "bad") }.to raise_error(ValueRecord::Error)
        expect { model.delete!("same@x.com") }.to raise_error(ValueRecord::Error)
        expect { model.find_each(batch_size: 1).to_a }.to raise_error(ArgumentError)
        expect(model.order(:id).pluck(:label)).to eq(["r1", "r2"])
      end
    end

    it "reloads schema on insert_all! and upsert_all with returning: :* after ALTER TABLE ADD COLUMN" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE bulk_ddl (id BIGSERIAL PRIMARY KEY, code TEXT NOT NULL UNIQUE, label TEXT NOT NULL)")
        model = build_model(adapter, :bulk_ddl)
        model.insert_all!([{code: "w0", label: "warm"}], returning: :*)

        conn.exec("ALTER TABLE bulk_ddl ADD COLUMN extra TEXT NOT NULL DEFAULT 'def'")
        inserted = model.insert_all!([{code: "i1", label: "a"}], returning: :*)
        expect(inserted.rows.first.extra).to eq("def")

        conn.exec("ALTER TABLE bulk_ddl ADD COLUMN extra2 TEXT NOT NULL DEFAULT 'u_def'")
        upserted = model.upsert_all([{code: "u1", label: "b"}], unique_by: :code, returning: :*)
        expect(upserted.rows.first.extra2).to eq("u_def")
      end
    end

    it "rejects PG-equivalent duplicate conflict keys consistently across batch sizes and handles DDL index swaps" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        [
          ["eq_ci", "CREATE TABLE eq_ci (id BIGSERIAL PRIMARY KEY, k CITEXT NOT NULL UNIQUE, v TEXT NOT NULL)", :k, [{k: "abc", v: "1"}, {k: "ABC", v: "2"}]],
          ["eq_ch", "CREATE TABLE eq_ch (id BIGSERIAL PRIMARY KEY, k CHAR(4) NOT NULL UNIQUE, v TEXT NOT NULL)", :k, [{k: "ab", v: "1"}, {k: "ab  ", v: "2"}]],
          ["eq_nu", "CREATE TABLE eq_nu (id BIGSERIAL PRIMARY KEY, k NUMERIC(10, 2) NOT NULL UNIQUE, v TEXT NOT NULL)", :k, [{k: BigDecimal("1.0"), v: "1"}, {k: BigDecimal("1.00"), v: "2"}]],
          ["eq_fl", "CREATE TABLE eq_fl (id BIGSERIAL PRIMARY KEY, k DOUBLE PRECISION NOT NULL UNIQUE, v TEXT NOT NULL)", :k, [{k: 0.0, v: "1"}, {k: -0.0, v: "2"}]],
          ["eq_nn", "CREATE TABLE eq_nn (id BIGSERIAL PRIMARY KEY, k TEXT, v TEXT NOT NULL, CONSTRAINT uq_nnd UNIQUE NULLS NOT DISTINCT (k))", :uq_nnd, [{k: nil, v: "1"}, {k: nil, v: "2"}]]
        ].each do |tbl, ddl, uby, rows|
          conn.exec(ddl)
          model = build_model(adapter, tbl)
          expect { model.upsert_all(rows, unique_by: uby, batch_size: 1) }.to raise_error(ArgumentError)
          expect { model.upsert_all(rows, unique_by: uby, batch_size: 10) }.to raise_error(ArgumentError)
        end

        conn.exec("CREATE TABLE lock_t (id BIGSERIAL PRIMARY KEY, slug TEXT NOT NULL, rev INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL, CONSTRAINT uq_sr UNIQUE (slug, rev))")
        lock_model = build_model(adapter, :lock_t, optimistic_locking: :rev)
        expect { lock_model.upsert_all([{slug: "s", rev: 0, body: "b"}], unique_by: %i[slug rev]) }.to raise_error(ArgumentError)
      end
    end

    it "refreshes inferred casters on warm models after ALTER COLUMN TYPE" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE evolve_t (id BIGSERIAL PRIMARY KEY, code INTEGER NOT NULL)")
        conn.exec("INSERT INTO evolve_t (code) VALUES (7)")
        model = build_model(adapter, :evolve_t)
        expect(model.first.code).to eq(7)

        conn.exec("ALTER TABLE evolve_t ALTER COLUMN code TYPE TEXT USING '007'")
        conn.exec("INSERT INTO evolve_t (code) VALUES ('abc')")
        model.schema_cache.invalidate(:evolve_t)

        expect(model.order(:id).to_a.map(&:code)).to eq(["007", "abc"])
        expect(model.order(:id).first.with(code: "xyz").code).to eq("xyz")
      end
    end
  end

  describe "Batch 5: SQL lexer, alias stripping, preloader/finder equivalence, attribute_types, calculations, and NaN" do
    it "accepts spaced modulo and UTF-8 identifiers before % in SqlExpression and strips commented/dollar-quoted aliases" do
      with_isolated_schema do |adapter, conn|
        conn.exec('CREATE TABLE lex_t (id BIGSERIAL PRIMARY KEY, amount INTEGER NOT NULL, d INTEGER NOT NULL, s INTEGER NOT NULL, "café" INTEGER NOT NULL)')
        conn.exec('INSERT INTO lex_t (amount, d, s, "café") VALUES (10, 5, 2, 10)')
        model = build_model(adapter, :lex_t)

        expect(model.where(ValueRecord::SqlExpression.new("amount % d = ?", 0)).count).to eq(1)
        expect(model.where(ValueRecord::SqlExpression.new("amount %d = ?", 0)).count).to eq(1)
        expect(model.where(ValueRecord::SqlExpression.new("(amount + d) %s = ?", 1)).count).to eq(1)
        expect(model.where(ValueRecord::SqlExpression.new("café%d = ?", 0)).count).to eq(1)

        [
          "amount AS total -- trailing comment",
          "amount /* AS fake */ AS real_total",
          "$$a AS b$$",
          "E'a\\' AS b' AS esc_label"
        ].each do |sql|
          expect(model.select(ValueRecord::SqlExpression.new(sql)).count).to eq(1)
        end
      end
    end

    it "handles citext batch boundaries, bpchar padding, and citext multi-key find" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE EXTENSION IF NOT EXISTS citext")
        conn.exec <<~SQL
          CREATE TABLE ci_owners (id INTEGER PRIMARY KEY, handle CITEXT NOT NULL);
          CREATE TABLE ci_profiles (id BIGSERIAL PRIMARY KEY, owner_handle CITEXT NOT NULL UNIQUE, bio TEXT NOT NULL);
          CREATE TABLE ci_tags (id BIGSERIAL PRIMARY KEY, owner_handle CITEXT NOT NULL, label TEXT NOT NULL);
          INSERT INTO ci_owners (id, handle) VALUES (1, 'abc'), (2, 'mid'), (3, 'ABC');
          INSERT INTO ci_profiles (owner_handle, bio) VALUES ('abc', 'one_bio'), ('mid', 'mid_bio');
          INSERT INTO ci_tags (owner_handle, label) VALUES ('abc', 't1'), ('abc', 't2');
          CREATE TABLE ci_pks (handle CITEXT PRIMARY KEY, val INTEGER NOT NULL);
          INSERT INTO ci_pks (handle, val) VALUES ('abc', 1), ('def', 2);
          CREATE TABLE ch_parents (id INTEGER PRIMARY KEY, code CHAR(4) NOT NULL);
          CREATE TABLE ch_children (id BIGSERIAL PRIMARY KEY, parent_code CHAR(4) NOT NULL, label TEXT NOT NULL);
          INSERT INTO ch_parents (id, code) VALUES (1, 'ab');
          INSERT INTO ch_children (parent_code, label) VALUES ('ab  ', 'c1');
        SQL

        stub_const("W2CiProfile", build_model(adapter, :ci_profiles))
        stub_const("W2CiTag", build_model(adapter, :ci_tags))
        owner_model = build_model(adapter, :ci_owners) do
          has_one :profile, class_name: "W2CiProfile", primary_key: :handle, foreign_key: :owner_handle
          has_many :tags, class_name: "W2CiTag", primary_key: :handle, foreign_key: :owner_handle
        end

        owners = owner_model.order(:id).to_a
        with_profiles = ValueRecord::Associations::Preloader.preload(owners, :profile, batch_size: 2)
        expect(with_profiles.map { |o| o.association(:profile)&.bio }).to eq(["one_bio", "mid_bio", "one_bio"])

        with_tags = ValueRecord::Associations::Preloader.preload(owners, :tags, batch_size: 2)
        expect(with_tags.map { |o| o.association(:tags).size }).to eq([2, 0, 2])

        ci_pk_model = build_model(adapter, :ci_pks)
        expect(ci_pk_model.find(["ABC", "DEF"]).size).to eq(2)

        stub_const("W2ChChild", build_model(adapter, :ch_children))
        ch_parent = build_model(adapter, :ch_parents) do
          has_many :ch_children, class_name: "W2ChChild", primary_key: :code, foreign_key: :parent_code
        end
        expect(ch_parent.includes(:ch_children).first.association(:ch_children).size).to eq(1)
      end
    end

    it "applies declared attribute_types consistently across create!, where, find, update_all, and upsert_all" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE typed_t (code TEXT PRIMARY KEY, tag TEXT NOT NULL)")
        upcase_codec = Class.new(ValueRecord::Types::Codec) do
          def cast(v, field: nil) = v&.to_s&.upcase
          def serialize(v, field: nil) = v&.to_s&.upcase
          def deserialize(v, field: nil) = v&.to_s&.upcase
        end.new(:text)

        model = build_model(adapter, :typed_t, primary_key: :code) do
          attribute_types(code: upcase_codec, tag: upcase_codec)
        end

        model.create!(code: "abc", tag: "foo")
        expect(conn.exec("SELECT code, tag FROM typed_t").first).to eq({"code" => "ABC", "tag" => "FOO"})
        expect(model.where(tag: "foo").count).to eq(1)
        expect(model.find("abc").code).to eq("ABC")

        model.where(code: "abc").update_all(tag: "bar")
        expect(conn.exec("SELECT tag FROM typed_t WHERE code = 'ABC'").getvalue(0, 0)).to eq("BAR")

        model.upsert_all([{code: "xyz", tag: "baz"}], unique_by: :code)
        expect(conn.exec("SELECT code, tag FROM typed_t WHERE code = 'XYZ'").first).to eq({"code" => "XYZ", "tag" => "BAZ"})
      end
    end

    it "fixes distinct+order+limit sum, limit+having sum, natural text exists?, and nested NaN equality/dirty tracking" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE calc_t (id INTEGER PRIMARY KEY, val INTEGER NOT NULL)")
        conn.exec("INSERT INTO calc_t (id, val) VALUES (1, 10), (2, 10), (3, 30)")
        calc_model = build_model(adapter, :calc_t)

        expect(calc_model.distinct.order(:id).limit(2).sum(:val)).to eq(10)
        expect(calc_model.limit(5).having(ValueRecord::SqlExpression.new("SUM(val) > 0")).sum(:val)).to eq(50)

        conn.exec("CREATE TABLE text_pks (name TEXT PRIMARY KEY)")
        conn.exec("INSERT INTO text_pks (name) VALUES ('O''Brien'), ('New York')")
        text_pk_model = build_model(adapter, :text_pks, primary_key: :name)
        expect(text_pk_model.exists?("O'Brien")).to be(true)
        expect(text_pk_model.exists?("New York")).to be(true)

        conn.exec("CREATE TABLE nan_t (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL, val DOUBLE PRECISION, vec DOUBLE PRECISION[])")
        conn.exec("INSERT INTO nan_t (label, val, vec) VALUES ('m1', 'NaN'::double precision, ARRAY['NaN'::double precision, 1.5])")
        nan_model = build_model(adapter, :nan_t)
        r1 = nan_model.first
        r2 = nan_model.first
        expect(r1).to eq(r2)
        expect(r1).to eql(r2)
        expect(r1.hash).to eq(r2.hash)
        expect(r1.with(label: "m2").changes.keys).to eq([:label])
      end
    end
  end

  describe "Wave 2 council follow-up regressions (10 items + nits)" do
    it "does not bypass BEGIN in child Threads or Fibers inheriting an empty transaction stack" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE inherit_tx (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
        model = build_model(adapter, :inherit_tx)

        child_fiber = nil
        child_thread = nil
        adapter.transaction do
          child_fiber = Fiber.new do
            adapter.transaction do
              model.create!(label: "rolled_back_fiber")
              raise ValueRecord::Rollback
            end
            adapter.transaction(requires_new: true) do
              model.create!(label: "committed_fiber")
            end
          end
          child_thread = Thread.new do
            sleep 0.05
            adapter.transaction do
              model.create!(label: "rolled_back_thread")
              raise ValueRecord::Rollback
            end
            adapter.transaction do
              model.create!(label: "committed_thread")
            end
          end
        end

        child_fiber.resume
        child_thread.join

        expect(model.order(:id).pluck(:label)).to contain_exactly("committed_fiber", "committed_thread")
      end
    end

    it "does not truncate varchar(n) on standalone named unique index upserts" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE trunc_t (id BIGSERIAL PRIMARY KEY, code VARCHAR(3) NOT NULL, label TEXT NOT NULL)")
        conn.exec("CREATE UNIQUE INDEX idx_trunc_code ON trunc_t (code)")
        model = build_model(adapter, :trunc_t)
        model.upsert_all([{code: "abc", label: "orig"}], unique_by: :idx_trunc_code)

        expect do
          model.upsert_all([{code: "abcdef", label: "overwrite"}], unique_by: :idx_trunc_code)
        end.to raise_error(ValueRecord::StatementError)

        expect(model.where(code: "abc").first.label).to eq("orig")
      end
    end

    it "rejects ambiguous non-UTC timezone abbreviations in German DateStyle timestamps" do
      codec = ValueRecord::Types::TimestampTzCodec.new(:timestamptz)
      expect(codec.deserialize("15.04.2025 12:30:45 UTC")).to eq(Time.utc(2025, 4, 15, 12, 30, 45))
      expect(codec.deserialize("15.04.2025 12:30:45 +02:00")).to eq(Time.utc(2025, 4, 15, 10, 30, 45))

      %w[CET CEST IST CST JST].each do |tz|
        expect { codec.deserialize("15.04.2025 12:30:45 #{tz}") }.to raise_error(ValueRecord::Types::CastError)
      end
    end

    it "rolls back abandoned borrowed-connection VR transactions on reap and commits subsequent transactions" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE reap_tx (id BIGSERIAL PRIMARY KEY, label TEXT NOT NULL)")
        model = build_model(adapter, :reap_tx)

        build_abandoned = lambda do
          enum = Enumerator.new do |yielder|
            adapter.transaction do
              model.create!(label: "abandoned")
              yielder << :paused
            end
          end
          expect(enum.next).to eq(:paused)
          nil
        end
        build_abandoned.call
        5.times { GC.start }

        adapter.transaction do
          model.create!(label: "durable")
        end

        expect(conn.transaction_status).to eq(PG::PQTRANS_IDLE)
        expect(model.order(:id).pluck(:label)).to eq(["durable"])
      end
    end

    it "uses a savepoint in with_single_row_guard inside an outer transaction" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE dup_outer (id BIGSERIAL PRIMARY KEY, email TEXT NOT NULL, label TEXT NOT NULL)")
        conn.exec("INSERT INTO dup_outer (email, label) VALUES ('same@x.com', 'r1'), ('same@x.com', 'r2'), ('uniq@x.com', 'r3')")
        model = build_model(adapter, :dup_outer, primary_key: :email)

        adapter.transaction do
          model.update!("uniq@x.com", label: "kept")
          expect { model.update!("same@x.com", label: "bad") }.to raise_error(ValueRecord::Error)
          expect(model.where(email: "same@x.com").order(:id).pluck(:label)).to eq(["r1", "r2"])
        end

        expect(model.order(:id).pluck(:label)).to eq(["r1", "r2", "kept"])
      end
    end

    it "preserves SELECT DISTINCT val when combining distinct, order, limit, and having on aggregates" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE dist_hav (id INTEGER PRIMARY KEY, val INTEGER NOT NULL)")
        conn.exec("INSERT INTO dist_hav (id, val) VALUES (1, 10), (2, 10), (3, 30)")
        model = build_model(adapter, :dist_hav)

        expect(model.distinct.order(:val).limit(2).having(ValueRecord::SqlExpression.new("SUM(val) > 0")).sum(:val)).to eq(40)
      end
    end

    it "catches UTF-8 and quoted-paren tautologies in BulkMutations" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE utf8_guard (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
        conn.exec("INSERT INTO utf8_guard (id, name) VALUES (1, 'é'), (2, 'b')")
        model = build_model(adapter, :utf8_guard)

        ["('é' = 'é')", "(name = 'é' OR 1 = 1)", "(')' = ')')"].each do |sql|
          expect { model.where(ValueRecord::SqlExpression.new(sql)).delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
        end
        expect(model.count).to eq(2)
      end
    end

    it "tracks dirty changes between 1D and 2D jsonb[] shapes and keeps DimensionalArray private" do
      expect { ValueRecord::Types::ArrayCodec::DimensionalArray }.to raise_error(NameError)

      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE j_shape (id BIGSERIAL PRIMARY KEY, docs JSONB[])")
        conn.exec("INSERT INTO j_shape (docs) VALUES ('{{1,2},{3,4}}'::jsonb[])")
        model = build_model(adapter, :j_shape)

        rec = model.first
        edited = rec.with(docs: [[1, 2], [3, 4]])
        expect(edited.changed?(:docs)).to be(true)
        saved = model.update!(edited)
        ndims = conn.exec_params("SELECT array_ndims(docs) FROM j_shape WHERE id = $1", [saved.id]).getvalue(0, 0).to_i
        expect(ndims).to eq(1)
      end
    end

    it "rejects borrowed ConnectionProvider reuse after fork" do
      skip "Process.fork is unavailable" unless Process.respond_to?(:fork)

      with_isolated_schema do |adapter, _conn|
        expect(adapter.execute("SELECT 1").rows).to eq([[1]])
        read_io, write_io = IO.pipe
        pid = Process.fork do
          read_io.close
          result = begin
            adapter.execute("SELECT 1")
            "unexpected_ok"
          rescue ValueRecord::ConnectionClosedError
            "closed_error"
          end
          write_io.write(result)
          write_io.close
          exit!(0)
        end
        write_io.close
        child_result = read_io.read
        read_io.close
        Process.wait(pid)

        expect(child_result).to eq("closed_error")
        expect(adapter.execute("SELECT 2").rows).to eq([[2]])
      end
    end

    it "memoizes dimensioned and dynamic ArrayCodec instances in Registry and aligns JsonCodec MAX_DEPTH with JSON" do
      registry = ValueRecord::Types.default_registry
      col = ValueRecord::Schema::ColumnMetadata.new(
        name: :matrix, position: 1, oid: 3807, sql_type: "jsonb[]",
        type_name: "_jsonb", type_modifier: -1, nullable: true,
        default_sql: nil, identity: nil, generated: nil, generated_sql: nil,
        primary_key: false, dimensions: 2
      )
      expect(registry.for_column(col)).to equal(registry.for_column(col))
      expect(registry.resolve_or_nil(type_name: "_citext")).to equal(registry.resolve_or_nil(type_name: "_citext"))

      json_codec = ValueRecord::Types::JsonCodec.new(:jsonb)
      ok_val = 1
      100.times { ok_val = [ok_val] }
      expect(json_codec.serialize(ok_val)).to be_a(String)

      too_deep = 1
      101.times { too_deep = [too_deep] }
      expect { json_codec.cast(too_deep) }.to raise_error(ValueRecord::Types::CastError)
    end

    it "normalizes bpchar spaces without stripping tabs and rounds numeric(p,s) conflict keys in upsert_all" do
      with_isolated_schema do |adapter, conn|
        conn.exec("CREATE TABLE nit_num (id BIGSERIAL PRIMARY KEY, k NUMERIC(10, 2) NOT NULL UNIQUE, v TEXT NOT NULL)")
        num_model = build_model(adapter, :nit_num)
        expect do
          num_model.upsert_all([{k: BigDecimal("1.231"), v: "1"}, {k: BigDecimal("1.234"), v: "2"}], unique_by: :k, batch_size: 1)
        end.to raise_error(ArgumentError)
        expect do
          num_model.upsert_all([{k: BigDecimal("-0.0"), v: "1"}, {k: BigDecimal("0.0"), v: "2"}], unique_by: :k, batch_size: 1)
        end.to raise_error(ArgumentError)

        conn.exec("CREATE TABLE nit_bp (k CHAR(4) PRIMARY KEY, v TEXT NOT NULL)")
        conn.exec("INSERT INTO nit_bp (k, v) VALUES ('a\t', 'tab'), ('a ', 'space')")
        bp_model = build_model(adapter, :nit_bp, primary_key: :k)
        found = bp_model.find(["a\t  ", "a   "])
        expect(found.map(&:v)).to eq(["tab", "space"])
      end
    end
  end
end
