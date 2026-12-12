# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "support/fixtures"
require "support/test_database"

RSpec.describe TestSupport::TestDatabase do
  it "refuses unsafe targets before connecting and keeps credentials out of errors" do
    expect(PG).not_to receive(:connect)
    allow(ENV).to receive(:[]).and_call_original

    names = %w[postgres template0 template1 production value_record app_production my_app_dev value_record_dev]
    names += ["", "#{"a" * 63}_test", "app_test?dbname=production", "%invalid"]
    names.each do |name|
      url = "postgres://alice:private@localhost/#{name}"
      allow(ENV).to receive(:[]).with("VALUE_RECORD_TEST_DATABASE_URL").and_return(url)

      %i[ensure_database! setup! connect reset! drop!].each do |operation|
        expect { described_class.public_send(operation) }.to raise_error(TestSupport::UnsafeDatabaseError) do |error|
          expect(error.message).not_to include("private")
        end
      end
    end
  end

  it "refuses to truncate a supplied connection to a non-test database" do
    connection = instance_double(PG::Connection, db: "app_production")
    expect(connection).not_to receive(:exec)
    expect { described_class.reset!(connection) }.to raise_error(TestSupport::UnsafeDatabaseError)
  end

  it "creates a disposable database and rebuilds all three tables on repeated setup" do
    name = "value_record_test_setup_#{SecureRandom.hex(6)}"
    described_class.setup!(name)
    described_class.with_connection(name) do |conn|
      conn.exec("INSERT INTO companies (name, slug) VALUES ('Example', 'example')")
    end

    described_class.setup!(name)
    described_class.with_connection(name) do |conn|
      expect(conn.db).to eq(name)
      expect(row_counts(conn)).to eq([0, 0, 0])
    end
  ensure
    described_class.drop!(name)
  end

  it "shares frozen fixture rows for duplicate, missing and unmatched values" do
    data = TestSupport::Fixtures.data
    expect(data).to be_frozen
    data.each_value do |rows|
      expect(rows).to be_frozen
      rows.each do |row|
        expect(row).to be_frozen
        expect(row.values).to all(be_frozen)
        expect([row[:created_at], row[:updated_at]]).to all(be_utc)
      end
    end

    companies, users, posts = data.values_at(:companies, :users, :posts)
    expect(companies.size).to be >= 3
    expect(companies).to include(a_hash_including(industry: nil))
    expect(companies.map { |c| c[:id] } - users.map { |u| u[:company_id] }).not_to be_empty

    expect(users.size).to be >= 5
    expect(users).to include(a_hash_including(id: 42, first_name: "Sam", last_name: "Rivera", active: true, email: a_kind_of(String)))
    expect(users).to include(a_hash_including(email: nil), a_hash_including(bio: nil), a_hash_including(active: false))
    expect(users.map { |u| u[:lock_version] }).to include(0, 2)
    expect(users.map { |u| u[:first_name] }.uniq.size).to be < users.size
    orphan = users.find { |u| u[:company_id].nil? }
    expect(posts.map { |p| p[:user_id] }).not_to include(orphan.fetch(:id))

    expect(posts.size).to be >= 4
    expect(posts).to include(a_hash_including(published: true, published_at: be_utc))
    expect(posts).to include(a_hash_including(published: false, published_at: nil, body: nil))
    expect(posts.map { |p| p[:title] }.uniq.size).to be < posts.size
  end

  def row_counts(conn)
    %w[companies users posts].map { |table| conn.exec("SELECT count(*) FROM #{table}").getvalue(0, 0).to_i }
  end

  context "with the configured database" do
    before(:context) { described_class.setup! }
    before do
      described_class.with_connection { |conn| expect(row_counts(conn)).to eq([0, 0, 0]) }
    end
    after { described_class.reset! }

    it "sets the time zone to UTC and closes the connection when the block raises" do
      connection = nil
      expect do
        described_class.with_connection do |conn|
          connection = conn
          expect(conn.exec("SHOW TIME ZONE").values).to eq([["UTC"]])
          raise "example failed"
        end
      end.to raise_error("example failed")
      expect(connection).to be_finished
    end

    it "removes all rows and restarts identities on the supplied connection" do
      described_class.with_connection do |conn|
        insert = "INSERT INTO companies (name, slug) VALUES ('New', 'new') RETURNING id"
        conn.exec(insert)
        conn.exec("INSERT INTO users (first_name, last_name) VALUES ('A', 'B')")
        conn.exec("INSERT INTO posts (user_id, title) VALUES (1, 'New')")

        described_class.reset!(conn)
        expect(row_counts(conn)).to eq([0, 0, 0])
        expect(conn.exec(insert).values).to eq([["1"]])
      end
    end

    it "replaces existing rows with the same data on every seed" do
      described_class.with_connection do |conn|
        conn.type_map_for_results = PG::BasicTypeMapForResults.new(conn)
        conn.exec("INSERT INTO companies (name, slug) VALUES ('Extra', 'extra')")

        2.times do
          counts = TestSupport::Fixtures.seed!(conn)
          expect(counts).to be_frozen
          expect(counts).to eq(TestSupport::Fixtures.data.transform_values(&:size))
          TestSupport::Fixtures.data.each do |table, rows|
            result = conn.exec("SELECT * FROM #{table} ORDER BY id")
            expect(result.map { |row| row.transform_keys(&:to_sym) }).to eq(rows)
          end
        end
      end
    end

    it "generates the next ID after each table's highest fixture ID" do
      described_class.with_connection do |conn|
        TestSupport::Fixtures.seed!(conn)
        inserts = {
          companies: "INSERT INTO companies (name, slug) VALUES ('New', 'new')",
          users: "INSERT INTO users (first_name, last_name) VALUES ('A', 'B')",
          posts: "INSERT INTO posts (user_id, title) VALUES (42, 'New')"
        }
        inserts.each do |table, sql|
          next_id = TestSupport::Fixtures.data.fetch(table).map { |row| row[:id] }.max + 1
          expect(conn.exec("#{sql} RETURNING id").values).to eq([[next_id.to_s]])
        end
      end
    end

    it "returns the block result and closes a direct block connection" do
      connection = described_class.connect { |conn| conn }
      expect(connection).to be_finished
    end
  end
end
