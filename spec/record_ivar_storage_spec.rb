# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Record per-column ivar storage and schema evolution" do
  before(:context) { TestSupport::TestDatabase.setup! }
  it "handles reserved, prefixed, and non-identifier column names without colliding with internal ivars" do
    model = Class.new(ValueRecord::Record)
    snapshot = model.send(
      :from_read_row,
      {
        id: 1,
        changes: "custom-changes",
        members: "custom-members",
        __vr_layout: "shadow-layout",
        __vr_baseline: "shadow-baseline",
        "first-name": "Ada",
        "price$usd": 42
      }
    )

    expect(snapshot).to be_frozen
    expect(snapshot.id).to eq(1)
    expect(snapshot.changes).to eq({})
    expect(snapshot.members).to eq(%i[id changes members __vr_layout __vr_baseline first-name price$usd])
    expect(snapshot[:changes]).to eq("custom-changes")
    expect(snapshot[:members]).to eq("custom-members")
    expect(snapshot[:__vr_layout]).to eq("shadow-layout")
    expect(snapshot[:__vr_baseline]).to eq("shadow-baseline")
    expect(snapshot[:"first-name"]).to eq("Ada")
    expect(snapshot[:"price$usd"]).to eq(42)
    expect(snapshot.to_h).to eq(
      id: 1,
      changes: "custom-changes",
      members: "custom-members",
      __vr_layout: "shadow-layout",
      __vr_baseline: "shadow-baseline",
      "first-name": "Ada",
      "price$usd": 42
    )
    expect(snapshot.to_h).to be_frozen

    updated = snapshot.with("first-name": "Grace", __vr_layout: "next-layout")
    expect(updated[:"first-name"]).to eq("Grace")
    expect(updated[:__vr_layout]).to eq("next-layout")
    expect(updated.changes).to eq(
      "first-name": ["Ada", "Grace"],
      __vr_layout: ["shadow-layout", "next-layout"]
    )
    expect(updated.changed?(:"first-name")).to be(true)
    expect(updated.changed?(:id)).to be(false)
  end

  it "demotes universal attr_readers to guarded readers across add, drop, and re-add schema changes" do
    model = Class.new(ValueRecord::Record)
    v1 = model.send(:from_read_row, id: 1, name: "Ada")
    expect(v1.name).to eq("Ada")

    # Add a column: old snapshot must raise NoMethodError, new snapshot reads it.
    v2 = model.send(:from_read_row, id: 2, name: "Grace", nickname: "G")
    expect(v2.nickname).to eq("G")
    expect(v1.respond_to?(:nickname)).to be(false)
    expect { v1.nickname }.to raise_error(NoMethodError)

    # Drop :name: v3 lacks :name, v1/v2 still read it via method_missing.
    v3 = model.send(:from_read_row, id: 3, nickname: "H")
    expect(v3.respond_to?(:name)).to be(false)
    expect { v3.name }.to raise_error(NoMethodError)
    expect(v1.name).to eq("Ada")
    expect(v2.name).to eq("Grace")

    # Re-add :name: must install a guarded reader so v3 still raises NoMethodError (not nil).
    v4 = model.send(:from_read_row, id: 4, name: "Lin", nickname: "L")
    expect(v4.name).to eq("Lin")
    expect(v1.name).to eq("Ada")
    expect(v3.respond_to?(:name)).to be(false)
    expect { v3.name }.to raise_error(NoMethodError)
  end

  it "demotes universal readers when Marshal.load introduces an older layout missing a column" do
    # Build two separate models with the same constant name to simulate loading an older payload.
    stub_const("VrMarshalOldNewTest", Class.new(ValueRecord::Record))
    VrMarshalOldNewTest.send(:from_read_row, id: 1, name: "Old")
    dumped_old = Marshal.dump(VrMarshalOldNewTest.send(:from_read_row, id: 1, name: "Old"))

    fresh_class = Class.new(ValueRecord::Record)
    stub_const("VrMarshalOldNewTest", fresh_class)
    current = VrMarshalOldNewTest.send(:from_read_row, id: 2, name: "New", bio: "present")
    expect(current.bio).to eq("present")

    loaded_old = Marshal.load(dumped_old) # standard:disable Security/MarshalLoad
    expect(loaded_old.id).to eq(1)
    expect(loaded_old.name).to eq("Old")
    expect(loaded_old.respond_to?(:bio)).to be(false)
    expect { loaded_old.bio }.to raise_error(NoMethodError)
    expect(current.bio).to eq("present")
  end

  it "hydrates reordered columns, NULLs, non-ASCII UTF-8, and timestamps through the compiled PG hydrator" do
    TestSupport::TestDatabase.with_connection do |conn|
      TestSupport::TestDatabase.reset!(conn)
      adapter = ValueRecord::Adapter.from_connection(conn)
      model = Class.new(ValueRecord::Record) do
        self.table_name = "users"
      end
      model.adapter = adapter

      conn.exec("INSERT INTO companies (id, name, slug, industry, active, created_at, updated_at) VALUES (1, 'Acme', 'acme', 'tech', true, NOW(), NOW())")
      conn.exec("INSERT INTO users (id, company_id, first_name, last_name, email, active, lock_version, bio, created_at, updated_at) VALUES (10, 1, 'Jürgen', 'Łukasz', 'u10@example.test', true, 0, NULL, '2025-05-01 12:34:56+00', '2025-05-01 12:34:56+00')")

      # Reordered full column select hits compiled hydrator with reordered op indices.
      rows = model.select(:email, :id, :updated_at, :created_at, :bio, :lock_version, :active, :last_name, :first_name, :company_id).to_a
      expect(rows.size).to eq(1)
      user = rows.first
      expect(user).to be_instance_of(model)
      expect(user).to be_frozen
      expect(user.id).to eq(10)
      expect(user.first_name).to eq("Jürgen")
      expect(user.first_name).to be_frozen
      expect(user.last_name).to eq("Łukasz")
      expect(user.bio).to be_nil
      expect(user.created_at).to be_utc
      expect(user.created_at).to be_frozen

      found = model.find(10)
      expect(found).to eq(user)
    end
  end
end
