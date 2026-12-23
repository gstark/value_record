# frozen_string_literal: true

require "securerandom"
require "spec_helper"
require "support/test_database"
require "value_record/migrations"

RSpec.describe ValueRecord::Migrations::Database do
  def with_unused_database
    name = "value_record_test_db_#{SecureRandom.hex(6)}"
    yield name, database_options(name)
  ensure
    TestSupport::TestDatabase.drop!(name)
  end

  def database_options(name)
    url = ENV["VALUE_RECORD_TEST_DATABASE_URL"]
    url ? {url:, dbname: name} : {dbname: name}
  end

  def catalog_row(name)
    PG.connect(ValueRecord::Config.new(**database_options("postgres")).to_pg_params) do |connection|
      connection.exec_params(<<~SQL, [name]).first
        SELECT pg_encoding_to_char(encoding) AS encoding, datcollate, datctype, pg_get_userbyid(datdba) AS owner
        FROM pg_database WHERE datname = $1
      SQL
    end
  end

  it "creates a UTF8 database whose collation differs from template1" do
    with_unused_database do |name, options|
      expect(described_class.create(options, encoding: "UTF8", collation: "en_US.UTF-8")).to be(true)
      expect(catalog_row(name)).to include(
        "encoding" => "UTF8", "datcollate" => "en_US.UTF-8", "datctype" => "en_US.UTF-8"
      )
    end
  end

  it "lets explicit locale settings override the collation and sets the owner" do
    with_unused_database do |name, options|
      owner = PG.connect(ValueRecord::Config.new(**database_options("postgres")).to_pg_params, &:user)
      described_class.create(options, collation: "en_US.UTF-8", lc_ctype: "C", owner:)
      expect(catalog_row(name)).to include("datcollate" => "en_US.UTF-8", "datctype" => "C", "owner" => owner)
    end
  end

  it "accepts a Config, a Hash or a URL" do
    with_unused_database do |name, options|
      config = ValueRecord::Config.new(**options)
      expect(described_class.exists?(config)).to be(false)
      described_class.create(config)
      expect(described_class.exists?(options)).to be(true)
      unless ENV["VALUE_RECORD_TEST_DATABASE_URL"]
        expect(described_class.exists?("postgresql:///#{name}")).to be(true)
      end
    end
  end

  it "raises for a duplicate database unless if_not_exists is set" do
    with_unused_database do |_name, options|
      expect(described_class.create(options, if_not_exists: true)).to be(true)
      expect(described_class.create(options, if_not_exists: true)).to be(false)
      expect { described_class.create(options) }
        .to raise_error(ValueRecord::Migrations::DatabaseError, /already exists/)
    end
  end

  it "drops a database and ignores a missing one only with if_exists" do
    with_unused_database do |_name, options|
      described_class.create(options)
      expect(described_class.drop(options)).to be(true)
      expect(described_class.exists?(options)).to be(false)
      expect { expect(described_class.drop(options)).to be(true) }.not_to output.to_stderr_from_any_process
      expect { described_class.drop(options, if_exists: false) }
        .to raise_error(ValueRecord::Migrations::DatabaseError, /does not exist/)
    end
  end

  it "drops a database that has an open connection only with force" do
    with_unused_database do |name, options|
      described_class.create(options)
      connection = TestSupport::TestDatabase.connect(name)
      expect { described_class.drop(options) }
        .to raise_error(ValueRecord::Migrations::DatabaseError, /being accessed by other users/)
      expect(described_class.drop(options, force: true)).to be(true)
      expect(described_class.exists?(options)).to be(false)
    ensure
      connection&.close
    end
  end

  it "requires a database name" do
    ["postgresql://localhost", {dbname: ""}].each do |config|
      %i[create drop exists?].each do |operation|
        expect { described_class.public_send(operation, config) }.to raise_error(ValueRecord::ConfigurationError)
      end
    end
  end

  it "reports a failed maintenance connection as a DatabaseError" do
    with_unused_database do |_name, options|
      expect { described_class.exists?(options, maintenance_db: "value_record_test_missing_database") }
        .to raise_error(ValueRecord::Migrations::DatabaseError)
    end
  end
end
