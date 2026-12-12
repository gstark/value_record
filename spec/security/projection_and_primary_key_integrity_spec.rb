# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Computed projection integrity and custom primary_key write parity" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  it "hydrates computed or aliased selects matching all column labels as read-only Projections" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE peers (
          id bigint PRIMARY KEY,
          peer_id bigint NOT NULL,
          label text NOT NULL
        )
      SQL
      adapter.execute("INSERT INTO peers (id, peer_id, label) VALUES (1, 2, 'first'), (2, 1, 'second')")

      model = Class.new(ValueRecord::Record) do
        self.table_name = "peers"
      end
      model.adapter = adapter

      swapped_sql = model.select(
        ValueRecord::SqlExpression.new("peer_id AS id"),
        ValueRecord::SqlExpression.new("id AS peer_id"),
        :label
      ).where(id: 1).to_a

      expect(swapped_sql.size).to eq(1)
      expect(swapped_sql.first).to be_a(ValueRecord::Projection)
      expect(swapped_sql.first).not_to be_a(ValueRecord::Record)
      expect(swapped_sql.first.id).to eq(2)
      expect(swapped_sql.first.peer_id).to eq(1)

      swapped_aliases = model.select(peer_id: :id, id: :peer_id, label: :label).where(id: 1).to_a
      expect(swapped_aliases.first).to be_a(ValueRecord::Projection)

      expect { model.update!(swapped_sql.first) }.to raise_error(TypeError)
      expect { model.delete!(swapped_sql.first) }.to raise_error(TypeError)
      expect(model.find(2).label).to eq("second")
    end
  end

  it "targets the custom primary_key consistently across find, update!, and delete!" do
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      adapter.execute(<<~SQL)
        CREATE TEMP TABLE peer_items (
          id bigint PRIMARY KEY,
          peer_id bigint NOT NULL UNIQUE,
          label text NOT NULL
        )
      SQL
      adapter.execute("INSERT INTO peer_items (id, peer_id, label) VALUES (1, 200, 'row-one'), (200, 1, 'row-two')")

      model = Class.new(ValueRecord::Record) do
        self.table_name = "peer_items"
        self.primary_key = :peer_id
      end
      model.adapter = adapter

      found = model.find(200)
      expect(found.id).to eq(1)
      expect(found.peer_id).to eq(200)
      expect(found.label).to eq("row-one")

      patched = model.update!(200, label: "patched-one")
      expect(patched.id).to eq(1)
      expect(patched.peer_id).to eq(200)
      expect(patched.label).to eq("patched-one")
      expect(model.find(1).label).to eq("row-two")

      updated = model.update!(patched.with(label: "snapshot-one"))
      expect(updated.id).to eq(1)
      expect(updated.label).to eq("snapshot-one")
      expect(model.find(1).label).to eq("row-two")

      deleted = model.delete!(200)
      expect(deleted.id).to eq(1)
      expect(deleted.peer_id).to eq(200)
      expect(deleted).not_to be_persisted

      remaining = model.order(:id).to_a
      expect(remaining.map(&:id)).to eq([200])
      expect(remaining.map(&:peer_id)).to eq([1])
    end
  end
end
