# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Adapter do
  let(:database) { TestSupport::TestDatabase }
  let(:adapter) do
    described_class.from_config({dbname: "value_record_test", pool_size: 1}, connector: ->(_) { database.connect })
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  after do
    adapter.close
    database.reset!
  end

  it "round-trips bound text, booleans, integers, floats and NULL" do
    binds = ["café 日本語 🚀", "O'Reilly \"quoted\" \\ back", true, false, 0, -42, 9_000_000_000, 1.25, -3.5, nil].freeze
    result = adapter.execute(<<~SQL, binds)
      SELECT $1::text, $2::text, $3::boolean, $4::boolean, $5::smallint, $6::integer,
             $7::bigint, $8::real, $9::double precision, $10::integer
    SQL

    expect(result.rows).to eq([binds])
  end

  it "keeps SQL punctuation in binds literal and leaves users intact" do
    binds = ["'; DROP TABLE users; --", "$1 OR 1=1"]
    adapter.execute("INSERT INTO users (first_name, last_name) VALUES ($1, $2)", binds)
    expect(adapter.execute("SELECT first_name, last_name FROM users").rows).to eq([binds])
  end

  it "quotes a PostgreSQL identifier with embedded double quotes" do
    expect(adapter.quote_ident('a"b.c')).to eq('"a""b.c"')
  end

  it "returns immutable rows, hashes and PostgreSQL column metadata" do
    result = adapter.execute("SELECT 42 AS id, 'café'::varchar(8) AS name")

    expect(result).to be_a(ValueRecord::Result).and be_frozen
    expect(result.columns).to eq(%w[id name]).and be_frozen
    expect(result.columns).to all(be_frozen)
    expect(result.column_types).to eq([
      ValueRecord::Result::Column.new("id", 23, 0, -1),
      ValueRecord::Result::Column.new("name", 1043, 0, 12)
    ]).and be_frozen
    expect(result.column_types).to all(be_frozen)
    expect(result.rows).to eq([[42, "café"]]).and be_frozen
    expect(result.rows.first).to be_frozen
    expect(result.rows.first.last).to be_frozen
    expect(result.rows.first.last.encoding).to eq(Encoding::UTF_8)
    expect(result.hashes).to eq([{"id" => 42, "name" => "café"}]).and be_frozen
    expect(result.hashes.first).to be_frozen
    expect(result).not_to be_empty
    expect(result.size).to eq(1)
    expect(result.length).to eq(1)
    expect(result.map(&:first)).to eq([42])
    expect(result.each.to_a).to eq(result.rows)
  end

  it "reports affected rows independently of the returned rows" do
    insert = adapter.execute("INSERT INTO users (first_name, last_name) VALUES ('A', 'B'), ('C', 'D')")
    expect(insert).to be_empty
    expect(insert.affected_rows).to eq(2)
    expect(adapter.execute("UPDATE users SET active = false WHERE first_name = 'A'").affected_rows).to eq(1)
    expect(adapter.execute("SELECT * FROM users").affected_rows).to eq(2)
    expect(adapter.execute("DELETE FROM users").affected_rows).to eq(2)
    expect(adapter.execute("DELETE FROM users").affected_rows).to eq(0)
  end

  context "with a borrowed driver connection" do
    let(:connection) { instance_double(PG::Connection, finished?: false) }
    let(:adapter) { described_class.from_connection(connection) }
    let(:result) { instance_double(PG::Result, nfields: 0, ntuples: 0, cmd_tuples: 0) }

    it "sends one parameterized command and clears its result" do
      expect(connection).to receive(:exec_params).with("SELECT $1, $2, $3, $4", ["t", "f", "7", nil]).once.and_return(result)
      expect(result).to receive(:clear).once
      adapter.execute("SELECT $1, $2, $3, $4", [true, false, 7, nil])
    end

    it "reads diagnostics before clearing a failed result exactly once" do
      failure = PG::Error.new("secret", result: result)
      allow(connection).to receive(:exec_params).and_return(result)
      allow(result).to receive(:nfields).and_raise(failure)
      expect(result).to receive(:error_field).with(PG::PG_DIAG_SQLSTATE).ordered.and_return("42601")
      expect(result).to receive(:error_field).with(PG::PG_DIAG_CONSTRAINT_NAME).ordered.and_return(nil)
      expect(result).to receive(:clear).once.ordered
      expect { adapter.execute("SELECT 1") }.to raise_error(ValueRecord::InvalidStatementError)
    end

    it "keeps connection failures as causes without including credentials in the message" do
      [PG::ConnectionBad, PG::UnableToSend].each do |klass|
        failure = klass.new("postgres://me:secret-password@localhost/test")
        allow(connection).to receive(:exec_params).and_raise(failure)

        expect { adapter.execute("SELECT 1") }.to raise_error(ValueRecord::ConnectionError) do |error|
          expect(error).to be_instance_of(ValueRecord::ConnectionError)
          expect(error.cause).to equal(failure)
          expect(error.message).to eq("PostgreSQL connection error")
        end
      end
    end

    it "clears the result if extraction fails" do
      allow(connection).to receive(:exec_params).and_return(result)
      allow(result).to receive(:nfields).and_raise("extraction failed")
      expect(result).to receive(:clear).once
      expect { adapter.execute("SELECT 1") }.to raise_error(RuntimeError, "extraction failed")
    end
  end

  describe "driver errors" do
    let(:secret) { "secret-bind-99@example.com" }
    let(:insert) { "INSERT INTO users (first_name, last_name, email) VALUES ('Sam', 'Lee', $1)" }

    it "reports the unique constraint without the duplicate email" do
      adapter.execute(insert, [secret])
      expect { adapter.execute(insert, [secret]) }.to raise_error(ValueRecord::UniqueViolation) do |error|
        expect(error).to be_instance_of(ValueRecord::UniqueViolation)
        expect(error.sqlstate).to eq("23505")
        expect(error.constraint_name).to eq("users_email_key")
        expect(error.message).to eq("PostgreSQL unique violation (SQLSTATE 23505, constraint: users_email_key)")
        expect(error.message).not_to include(secret)
        expect(error.cause).to be_a(PG::Error)
        expect(error.cause.result).to be_cleared
      end
    end

    it "returns a healthy connection to its pool immediately after a unique violation" do
      expect(adapter).to be_owned
      connection = adapter.with_connection { |conn| conn }
      adapter.execute(insert, [secret])
      expect { adapter.execute(insert, [secret]) }.to raise_error(ValueRecord::UniqueViolation)
      expect(adapter.execute("SELECT count(*) FROM users").rows).to eq([[1]])
      adapter.with_connection { |conn| expect(conn).to equal(connection) }
      adapter.close
      expect(adapter).to be_closed
      expect(connection).to be_finished
    end

    it "recognizes connection and shutdown SQLSTATEs" do
      %w[08006 57P01 57P02 57P03].each do |state|
        expect { adapter.execute("DO $$ BEGIN RAISE SQLSTATE '#{state}'; END $$") }
          .to raise_error(ValueRecord::ConnectionError) do |error|
            expect(error).to be_instance_of(ValueRecord::ConnectionError)
            expect(error.cause).to be_a(PG::Error)
            expect(error.message).to eq("PostgreSQL connection error (SQLSTATE #{state})")
          end
      end
    end

    it "classifies server errors by SQLSTATE and omits unsafe diagnostics" do
      {
        "23514" => ValueRecord::CheckViolation,
        "23P01" => ValueRecord::ConstraintViolation,
        "40001" => ValueRecord::SerializationFailure,
        "40P01" => ValueRecord::DeadlockDetected,
        "57014" => ValueRecord::QueryCanceled,
        "22012" => ValueRecord::StatementError
      }.each do |state, klass|
        expect_statement_error(klass, state) do
          adapter.execute(<<~SQL)
            DO $$ BEGIN
              RAISE SQLSTATE '#{state}' USING CONSTRAINT = 'secret-bind-99@example.com';
            END $$
          SQL
        end
      end
    end

    it "reports invalid SQL without copying statement text" do
      expect_statement_error(ValueRecord::InvalidStatementError, "42703") do
        adapter.execute("SELECT unknown_column, $1::text /* secret-bind-99@example.com */", [secret])
      end
    end

    it "identifies the foreign key without the missing key value" do
      expect_statement_error(ValueRecord::ForeignKeyViolation, "23503", constraint: "users_company_id_fkey") do
        adapter.execute("INSERT INTO users (company_id, first_name, last_name) VALUES ($1, $2, 'Lee')", [123456, secret])
      end
    end

    def expect_statement_error(klass, state, constraint: nil, &block)
      expect(&block).to raise_error(klass) do |error|
        expect(error).to be_instance_of(klass)
        expect(error.sqlstate).to eq(state)
        expect(error.constraint_name).to eq(constraint)
        expect(error.cause).to be_a(PG::Error)
        expect(error.message).to include("SQLSTATE #{state}")
        expect(error.message).not_to include(secret)
      end
    end

    it "omits the failing row from a not-null violation" do
      expect_statement_error(ValueRecord::NotNullViolation, "23502") do
        adapter.execute("INSERT INTO users (email) VALUES ($1)", [secret])
      end
    end
  end

  it "leaves a borrowed connection open after a statement error and close" do
    database.connect do |connection|
      borrowed = described_class.from_connection(connection)
      expect(borrowed).not_to be_owned
      expect { borrowed.execute("SELECT FROM") }.to raise_error(ValueRecord::InvalidStatementError)
      expect(borrowed.execute("SELECT 1").rows).to eq([[1]])
      borrowed.close
      expect(borrowed).to be_closed
      expect(connection).not_to be_finished
    end
  end

  it "requires a connection provider" do
    expect { described_class.new(Object.new) }.to raise_error(ValueRecord::ConfigurationError)
  end

  it "shows ownership and lifecycle without exposing provider credentials" do
    provider = ValueRecord::ConnectionProvider.from_config({dbname: "value_record_test", password: "secret-password"})
    configured = described_class.new(provider)
    expect(configured.provider).to equal(provider)
    expect(configured.inspect).to eq("#<ValueRecord::Adapter owned=true closed=false>")
    expect(configured.to_s).to eq(configured.inspect)
  ensure
    configured&.close
  end

  it "decodes PostgreSQL nonfinite floats" do
    values = [Float::INFINITY, -Float::INFINITY, Float::NAN]
    row = adapter.execute("SELECT $1::real, $2::float8, $3::float8", values).rows.first
    expect(row.take(2)).to eq(values.take(2))
    expect(row.last).to be_nan
  end

  describe "prepared statement cache" do
    it "reuses opaque prepared statement names, evicts LRU entries, and cleans up borrowed connections on close" do
      database.connect do |connection|
        borrowed = described_class.from_connection(connection, prepared_statement_limit: 2)
        expect(borrowed).to be_prepared_statements

        expect(borrowed.execute("SELECT $1::int AS a", [1], preparable: true).rows).to eq([[1]])
        expect(borrowed.execute("SELECT $1::int AS b", [2], preparable: true).rows).to eq([[2]])
        expect(borrowed.execute("SELECT $1::int AS a", [3], preparable: true).rows).to eq([[3]])

        names = connection.exec("SELECT name FROM pg_prepared_statements ORDER BY name").column_values(0)
        expect(names.length).to eq(2)
        expect(names).to all(match(/\Avr_\d+_[12]\z/))
        prefix = names.first.sub(/_1\z/, "")
        expect(names).to eq(["#{prefix}_1", "#{prefix}_2"])

        # Third distinct statement evicts _2 (LRU) because _1 was just used.
        expect(borrowed.execute("SELECT $1::int AS c", [4], preparable: true).rows).to eq([[4]])
        names_after_eviction = connection.exec("SELECT name FROM pg_prepared_statements ORDER BY name").column_values(0)
        expect(names_after_eviction).to eq(["#{prefix}_1", "#{prefix}_3"])

        borrowed.close
        expect(connection.exec("SELECT name FROM pg_prepared_statements").ntuples).to eq(0)
      end
    end

    it "can be disabled via prepared_statements: false for transaction poolers" do
      database.connect do |connection|
        borrowed = described_class.from_connection(connection, prepared_statements: false)
        expect(borrowed).not_to be_prepared_statements

        expect(borrowed.execute("SELECT $1::int", [42], preparable: true).rows).to eq([[42]])
        expect(connection.exec("SELECT name FROM pg_prepared_statements").ntuples).to eq(0)
        borrowed.close
      end
    end

    it "invalidates and retries once on cached plan change (0A000) outside transactions" do
      database.connect do |connection|
        borrowed = described_class.from_connection(connection)
        connection.exec("CREATE TEMP TABLE ps_plan_test (id int)")
        connection.exec("INSERT INTO ps_plan_test VALUES (1)")

        expect(borrowed.execute("SELECT * FROM ps_plan_test", preparable: true).rows).to eq([[1]])
        connection.exec("ALTER TABLE ps_plan_test ADD COLUMN label text DEFAULT 'ok'")

        expect(borrowed.execute("SELECT * FROM ps_plan_test", preparable: true).rows).to eq([[1, "ok"]])
        borrowed.close
      end
    end
  end
end
