# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "PostgreSQL citext key folding" do
  before(:context) do
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection { |conn| conn.exec("CREATE EXTENSION IF NOT EXISTS citext") }
  end

  around do |example|
    TestSupport::TestDatabase.with_connection do |conn|
      @connection = conn
      @adapter = ValueRecord::Adapter.from_connection(conn)
      example.run
    end
  end

  before do
    @connection.exec("CREATE TEMP TABLE folding_cities (code citext PRIMARY KEY, name text)")
    @connection.exec("CREATE TEMP TABLE folding_offices (id serial PRIMARY KEY, city_code citext)")
    adapter = @adapter
    stub_const("FoldingCity", Class.new(ValueRecord::Record) do
      table_name :folding_cities
      primary_key :code
      self.adapter = adapter
    end)
    stub_const("FoldingOffice", Class.new(ValueRecord::Record) do
      table_name :folding_offices
      self.adapter = adapter
    end)
    FoldingOffice.belongs_to :city, class_name: "FoldingCity", primary_key: :code, foreign_key: :city_code
    FoldingCity.has_one :office, class_name: "FoldingOffice", primary_key: :code, foreign_key: :city_code
    FoldingCity.has_many :offices, class_name: "FoldingOffice", primary_key: :code, foreign_key: :city_code
  end

  it "matches a scalar find and deduplicates keys in request order" do
    @connection.exec("INSERT INTO folding_cities (code) VALUES ('istanbul'), ('ankara')")
    expect(FoldingCity.find("İSTANBUL").code).to eq("istanbul")
    expect(FoldingCity.find(["İSTANBUL"]).map(&:code)).to eq(["istanbul"])
    expect(FoldingCity.find(%w[İSTANBUL ankara istanbul]).map(&:code)).to eq(%w[istanbul ankara])
  end

  it "folds stored keys in one query when the requested keys are ASCII" do
    @connection.exec("INSERT INTO folding_cities (code) VALUES ('İstanbul'), ('İzmir')")
    queries = @adapter.capture_queries { FoldingCity.find(%w[izmir istanbul]) }
    expect(queries.result.map(&:code)).to eq(%w[İzmir İstanbul])
    expect(queries.events.size).to eq(2)
  end

  def seed_pair(city, office)
    @connection.exec_params("INSERT INTO folding_cities (code) VALUES ($1)", [city])
    @connection.exec_params("INSERT INTO folding_offices (city_code) VALUES ($1)", [office])
  end

  [%w[istanbul İSTANBUL], %w[İstanbul istanbul]].each do |city, office|
    it "matches singular associations for #{city} and #{office}" do
      seed_pair(city, office)
      expect(FoldingOffice.preload(:city).to_a.first.association(:city)&.code).to eq(city)
      expect(FoldingCity.preload(:office).to_a.first.association(:office)&.city_code).to eq(office)
    end

    it "groups included offices for #{city} and #{office}" do
      seed_pair(city, office)
      offices = FoldingCity.includes(:offices).to_a.first.association(:offices)
      expect(offices.map(&:city_code)).to eq([office])
    end
  end

  [1, 2].each do |size|
    it "rejects duplicate conflict keys before writing with batch size #{size}" do
      rows = [{code: "İSTANBUL", name: "first"}, {code: "istanbul", name: "second"}]
      expect { FoldingCity.upsert_all(rows, unique_by: :code, batch_size: size) }
        .to raise_error(ArgumentError, /Duplicate conflict key/)
      expect(FoldingCity.all.to_a).to be_empty
    end
  end

  it "adds no folding queries for ASCII keys" do
    seed_pair("istanbul", "ISTANBUL")
    expect(@adapter.capture_queries { FoldingCity.find(%w[ISTANBUL istanbul]) }.events.size).to eq(1)
    expect(@adapter.capture_queries { FoldingOffice.preload(:city).to_a }.events.size).to eq(2)
    expect(@adapter.capture_queries { FoldingCity.includes(:offices, :office).to_a }.events.size).to eq(3)
    writes = @adapter.capture_queries do
      FoldingCity.upsert_all([{code: "ISTANBUL", name: "one"}, {code: "ANKARA", name: "two"}], unique_by: :code)
    end
    expect(writes.events.size).to eq(1)
  end

  it "folds all components of a composite conflict key together" do
    @connection.exec("ALTER TABLE folding_cities ADD COLUMN region citext, ADD UNIQUE (code, region)")
    rows = [{code: "İzmir", region: "İSTANBUL", name: "one"}, {code: "izmir", region: "istanbul", name: "two"}]
    queries = @adapter.capture_queries do
      expect { FoldingCity.upsert_all(rows, unique_by: [:code, :region]) }
        .to raise_error(ArgumentError, /Duplicate conflict key/)
    end
    expect(queries.events.size).to eq(1)
  end
end
