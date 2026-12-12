# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"
require "value_record/record"

RSpec.describe ValueRecord::Persistence, "single-row writes and PostgreSQL table inheritance" do
  before(:context) { TestSupport::TestDatabase.setup! }

  # Autocommit on purpose: no outer transaction, so only the write guard can undo a multi-row write.
  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec("SET client_min_messages TO warning")
      drop_tables
      example.run
    ensure
      drop_tables
    end
  end

  def drop_tables
    @connection.exec("DROP TABLE IF EXISTS vr_inh_parent, vr_inh_part CASCADE")
  end

  def create_inherited_tables
    @connection.exec(<<~SQL)
      CREATE TABLE vr_inh_parent (id bigint PRIMARY KEY, name text NOT NULL);
      CREATE TABLE vr_inh_child (extra text) INHERITS (vr_inh_parent);
      ALTER TABLE vr_inh_child ADD PRIMARY KEY (id);
    SQL
  end

  def create_partitioned_table
    @connection.exec(<<~SQL)
      CREATE TABLE vr_inh_part (id bigint PRIMARY KEY, name text NOT NULL) PARTITION BY RANGE (id);
      CREATE TABLE vr_inh_part_low PARTITION OF vr_inh_part FOR VALUES FROM (0) TO (100);
      CREATE TABLE vr_inh_part_high PARTITION OF vr_inh_part FOR VALUES FROM (100) TO (1000);
      INSERT INTO vr_inh_part (id, name) VALUES (1, 'a'), (2, 'b'), (150, 'c'), (151, 'd');
    SQL
  end

  def model_for(table_name)
    model = Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence
    end
    model.table_name = table_name
    model.adapter = @adapter
    model
  end

  def primary_key_column(table_name)
    metadata = ValueRecord::Schema::Introspector.new(@adapter).inspect_table(table_name)
    metadata.column!(metadata.primary_key)
  end

  def names(table_name)
    @connection.exec("SELECT id, name FROM ONLY #{table_name} ORDER BY id").values
  end

  describe "schema introspection" do
    it "reports a classic inheritance parent primary key as not unique" do
      create_inherited_tables

      expect(primary_key_column(:vr_inh_parent).unique).to be(false)
    end

    it "reports a leaf child table primary key as unique" do
      create_inherited_tables

      expect(primary_key_column(:vr_inh_child).unique).to be(true)
    end

    it "reports a declarative partitioned table primary key as unique" do
      create_partitioned_table

      expect(primary_key_column(:vr_inh_part).unique).to be(true)
    end
  end

  describe "inheritance parent with a primary key shared by parent and child rows" do
    before do
      create_inherited_tables
      @connection.exec(<<~SQL)
        INSERT INTO vr_inh_parent (id, name) VALUES (1, 'parent');
        INSERT INTO vr_inh_child (id, name, extra) VALUES (1, 'child', 'x');
      SQL
    end

    it "rolls back update! by key when it touches more than one row" do
      expect { model_for(:vr_inh_parent).update!(1, name: "changed") }
        .to raise_error(ValueRecord::Error, /return 1 row, got 2/)

      expect(@connection.transaction_status).to eq(PG::PQTRANS_IDLE)
      expect(names(:vr_inh_parent)).to eq([["1", "parent"]])
      expect(names(:vr_inh_child)).to eq([["1", "child"]])
    end

    it "rolls back update! of a record snapshot when it touches more than one row" do
      model = model_for(:vr_inh_parent)
      record = model.where(name: "parent").first.with(name: "changed")

      expect { model.update!(record) }
        .to raise_error(ValueRecord::Error, /return 1 row, got 2/)

      expect(names(:vr_inh_parent)).to eq([["1", "parent"]])
      expect(names(:vr_inh_child)).to eq([["1", "child"]])
    end

    it "rolls back delete! when it removes more than one row" do
      expect { model_for(:vr_inh_parent).delete!(1) }
        .to raise_error(ValueRecord::Error, /return 1 row, got 2/)

      expect(@connection.transaction_status).to eq(PG::PQTRANS_IDLE)
      expect(names(:vr_inh_parent)).to eq([["1", "parent"]])
      expect(names(:vr_inh_child)).to eq([["1", "child"]])
    end

    it "refuses keyset batching on the parent" do
      expect { model_for(:vr_inh_parent).find_each.to_a }
        .to raise_error(ArgumentError, /unique constraint or unique index/)
    end
  end

  describe "inheritance parent where one row matches the key" do
    before do
      create_inherited_tables
      @connection.exec(<<~SQL)
        INSERT INTO vr_inh_parent (id, name) VALUES (1, 'parent');
        INSERT INTO vr_inh_child (id, name, extra) VALUES (2, 'child', 'x');
      SQL
    end

    it "updates the single parent row" do
      record = model_for(:vr_inh_parent).update!(1, name: "changed")

      expect(record.name).to eq("changed")
      expect(names(:vr_inh_parent)).to eq([["1", "changed"]])
    end

    it "updates the single child row through the parent" do
      model_for(:vr_inh_parent).update!(2, name: "changed")

      expect(names(:vr_inh_child)).to eq([["2", "changed"]])
    end

    it "deletes the single row through the parent" do
      record = model_for(:vr_inh_parent).delete!(2)

      expect(record.id).to eq(2)
      expect(names(:vr_inh_child)).to eq([])
      expect(names(:vr_inh_parent)).to eq([["1", "parent"]])
    end
  end

  describe "declarative partitioned table" do
    before { create_partitioned_table }

    it "updates and deletes one row" do
      model = model_for(:vr_inh_part)

      expect(model.update!(150, name: "changed").name).to eq("changed")
      expect(model.delete!(2).id).to eq(2)
      expect(@connection.exec("SELECT id, name FROM vr_inh_part ORDER BY id").values)
        .to eq([["1", "a"], ["150", "changed"], ["151", "d"]])
    end

    it "supports keyset batching across partitions" do
      batches = model_for(:vr_inh_part).find_in_batches(batch_size: 3).to_a

      expect(batches.map { |batch| batch.map(&:id) }).to eq([[1, 2, 150], [151]])
    end
  end
end
