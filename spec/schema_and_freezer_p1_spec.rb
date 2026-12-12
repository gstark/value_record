# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"

RSpec.describe "Schema binding, attribute_types, ALTER TABLE reload, and ValueFreezer fixes (P1 #27, #38, #40, #41, #52)" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "preserves explicit primary_key nil across RowMapper schema binding (P1 #27)" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)

      keyless_user = Class.new(ValueRecord::Record) do
        table_name :users
        primary_key nil
      end
      keyless_user.adapter = adapter

      rows = keyless_user.order(:id).limit(2).to_a
      expect(rows.size).to eq(2)
      expect(keyless_user.primary_key).to be_nil
      expect(keyless_user.primary_key_explicit?).to be(true)
      expect { keyless_user.find(rows.first.id) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
    end
  end

  it "preserves pre-declared attribute_types overrides across bind_schema and applies them to pluck/pick (P1 #38)" do
    TestSupport::TestDatabase.with_connection do |connection|
      TestSupport::Fixtures.seed!(connection)
      adapter = ValueRecord::Adapter.from_connection(connection)

      upcase_codec = Class.new do
        def cast(value, field: nil)
          value&.to_s&.upcase
        end
      end.new

      # Cold pluck/pick before any full-record read
      cold_model = Class.new(ValueRecord::Record) do
        table_name :users
        attribute_types first_name: upcase_codec
      end
      cold_model.adapter = adapter

      picked = cold_model.order(:id).pick(:first_name)
      expect(picked).to eq(picked.upcase)
      plucked = cold_model.order(:id).limit(2).pluck(:first_name, :email)
      expect(plucked.map(&:first)).to all(satisfy { |name| name == name.upcase })

      # Full-record read must preserve the custom codec during bind_schema
      records = cold_model.order(:id).limit(2).to_a
      expect(cold_model.attribute_types[:first_name]).to equal(upcase_codec)
      expect(records.map(&:first_name)).to eq(plucked.map(&:first))
      expect(records.first.first_name).to be_frozen

      # Warm pluck/pick after bind_schema also preserves custom codec
      expect(cold_model.order(:id).limit(2).pluck(:first_name)).to eq(records.map(&:first_name))
    end
  end

  it "preserves Hash#compare_by_identity and deeply freezes custom PORO instance variables (P1 #40)" do
    k1 = +"same"
    k2 = +"same"
    id_hash = {}.compare_by_identity
    id_hash[k1] = [1, 2]
    id_hash[k2] = [3, 4]

    frozen_hash = ValueRecord::ValueFreezer.freeze_copy(id_hash)
    expect(frozen_hash).to be_frozen
    expect(frozen_hash).to be_compare_by_identity
    expect(frozen_hash.size).to eq(2)
    expect(frozen_hash.values).to all(be_frozen)

    poro_class = Class.new do
      attr_reader :tags, :meta

      def initialize(tags, meta)
        @tags = tags
        @meta = meta
      end
    end

    tags = ["a", "b"]
    meta = {nested: [1]}
    poro = poro_class.new(tags, meta).freeze

    frozen_poro = ValueRecord::ValueFreezer.freeze_copy(poro)
    expect(frozen_poro).to be_frozen
    expect(frozen_poro.tags).to be_frozen
    expect(frozen_poro.tags.first).to be_frozen
    expect(frozen_poro.meta).to be_frozen
    expect(frozen_poro.meta[:nested]).to be_frozen

    # Mutating caller inputs must not affect the frozen copy.
    tags << "c"
    meta[:nested] << 2
    expect(frozen_poro.tags).to eq(["a", "b"])
    expect(frozen_poro.meta[:nested]).to eq([1])
  end

  it "freezes deep shared DAGs in linear time while still rejecting cycles (P1 #52)" do
    node = [+"leaf"]
    30.times { node = [node, node] }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    frozen = ValueRecord::ValueFreezer.freeze_copy(node)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(elapsed).to be < 0.25
    expect(frozen).to be_frozen
    expect(frozen[0]).to equal(frozen[1])

    cyclic = []
    cyclic << cyclic
    expect { ValueRecord::ValueFreezer.freeze_copy(cyclic) }.to raise_error(ValueRecord::CyclicValueError)
  end

  it "reloads cached schema metadata transparently after ALTER TABLE ADD COLUMN and DROP COLUMN (P1 #41)" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("CREATE TEMP TABLE ddl_evolve_test (id serial PRIMARY KEY, name text NOT NULL)")
      connection.exec("INSERT INTO ddl_evolve_test (name) VALUES ('Alice')")

      model = Class.new(ValueRecord::Record) do
        table_name :ddl_evolve_test
      end
      model.adapter = adapter

      first = model.first
      expect(first.members).to eq(%i[id name])
      expect(first.name).to eq("Alice")

      # Warm find cache as well
      expect(model.find(first.id).name).to eq("Alice")

      # Live DDL: ADD COLUMN
      connection.exec("ALTER TABLE ddl_evolve_test ADD COLUMN nickname text DEFAULT 'ali'")

      all_rows = model.all.to_a
      expect(all_rows.size).to eq(1)
      expect(all_rows.first.members).to eq(%i[id name nickname])
      expect(all_rows.first.nickname).to eq("ali")
      expect(model.find(first.id).nickname).to eq("ali")

      # Live DDL: ADD another column right before create!
      connection.exec("ALTER TABLE ddl_evolve_test ADD COLUMN badge text DEFAULT 'gold'")
      created = model.create!(name: "Bob")
      expect(created.members).to eq(%i[id name nickname badge])
      expect(created.badge).to eq("gold")

      # Live DDL: DROP COLUMN
      connection.exec("ALTER TABLE ddl_evolve_test DROP COLUMN badge")
      after_drop = model.find(created.id)
      expect(after_drop.members).to eq(%i[id name nickname])
      expect(after_drop.name).to eq("Bob")
    end
  end
end
