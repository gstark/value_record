# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Schema::Cache, "search_path" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:cache) { adapter.default_schema_cache }
  let(:item) do
    Class.new(ValueRecord::Record).tap do |model|
      model.table_name = :items
      model.adapter = adapter
    end
  end

  before(:context) { TestSupport::TestDatabase.setup! }

  before do
    connection.exec(<<~SQL)
      CREATE SCHEMA tenant_a;
      CREATE SCHEMA tenant_b;
      CREATE TABLE tenant_a.items (id bigint PRIMARY KEY, label text UNIQUE);
      CREATE TABLE tenant_b.items (code text PRIMARY KEY, label text, quantity integer);
    SQL
  end

  after do
    connection.exec("SET client_min_messages TO warning; DROP SCHEMA tenant_a, tenant_b CASCADE")
    connection.close
  end

  it "reuses metadata only for the same effective search path" do
    adapter.execute("SET search_path TO tenant_a")
    first = cache.fetch(:items)
    expect(first).to have_attributes(schema: "tenant_a", primary_key: :id)
    expect(first.column!(:label).unique).to be(true)

    adapter.execute("SET search_path TO tenant_b")
    expect(cache.cached?(:items)).to be(false)
    second = cache.fetch(:items)
    expect(second).to have_attributes(schema: "tenant_b", primary_key: :code)
    expect(second.column!(:label).unique).to be(false)
    expect(connection).not_to receive(:exec_params)
    expect(cache.fetch("items")).to equal(second)
  end

  it "invalidates one resolved schema or all paths for a table" do
    adapter.execute("SET search_path TO tenant_a")
    cache.fetch(:items)
    adapter.execute("SET search_path TO tenant_b")
    second = cache.fetch(:items)
    cache.invalidate(:items, schema: "tenant_a")
    expect(cache.size).to eq(1)
    expect(cache.fetch(:items)).to equal(second)
    adapter.execute("SET search_path TO tenant_a")
    expect(cache.cached?(:items)).to be(false)
    cache.fetch(:items)
    cache.invalidate(:items)
    expect(cache.size).to eq(0)
  end

  it "uses the active primary key and columns for reads and writes" do
    adapter.execute("SET search_path TO tenant_a")
    first = item.create!(id: 42, label: "alpha")
    expect(item.first!).to eq(first)
    item.update!(first.with(label: "updated"))
    expect(item.where(id: 42).first!.label).to eq("updated")
    expect(item.delete!(42).id).to eq(42)

    adapter.execute("SET search_path TO tenant_b")
    second = item.create!(code: "B", label: "beta", quantity: 2)
    expect(item.first!).to eq(second)
    item.update!(second.with(quantity: 3))
    expect(item.where(code: "B").first!.quantity).to eq(3)
    expect(item.delete!("B").code).to eq("B")
  end

  it "can reuse SELECT * inside a transaction after the result columns change" do
    adapter.execute("SET search_path TO tenant_a")
    expect(item.all.to_a).to be_empty
    adapter.transaction do
      adapter.execute("SET LOCAL search_path TO tenant_b")
      expect(item.all.to_a).to be_empty
    end
  end

  [:commit, :rollback].each do |outcome|
    it "restores the outer path after SET LOCAL and #{outcome}" do
      adapter.execute("SET search_path TO tenant_a")
      outer = cache.fetch(:items)
      adapter.transaction do
        adapter.execute("SET LOCAL search_path TO tenant_b")
        expect(cache.fetch(:items).schema).to eq("tenant_b")
        raise ValueRecord::Rollback if outcome == :rollback
      end
      expect(cache.fetch(:items)).to equal(outer)
    end
  end

  it "tracks SET through rolled back and released savepoints" do
    adapter.execute("SET search_path TO tenant_a")
    adapter.transaction do
      adapter.transaction(requires_new: true) do
        adapter.execute("SET search_path TO tenant_b")
        expect(cache.fetch(:items).schema).to eq("tenant_b")
        raise ValueRecord::Rollback
      end
      expect(cache.fetch(:items).schema).to eq("tenant_a")
      adapter.transaction(requires_new: true) { adapter.execute("SET search_path TO tenant_b") }
      expect(cache.fetch(:items).schema).to eq("tenant_b")
      raise ValueRecord::Rollback
    end
    expect(cache.fetch(:items).schema).to eq("tenant_a")
  end

  it "resolves the configured and reset paths" do
    adapter.execute("SET search_path TO tenant_a")
    expect(cache.fetch(:items).schema).to eq("tenant_a")
    adapter.execute("SELECT set_config('search_path', $1, false)", ["tenant_b"])
    expect(cache.fetch(:items).schema).to eq("tenant_b")
    adapter.execute("RESET search_path")
    expect(cache.cached?(:items)).to be(false)
    expect(cache.fetch(:users).schema).to eq("public")
  end

  it "detects raw connection switches even when a projection still matches" do
    connection.exec("SET search_path TO tenant_a")
    expect(cache.fetch(:items).schema).to eq("tenant_a")
    connection.exec("SET search_path TO tenant_b")
    connection.exec("INSERT INTO items VALUES ('B', 'beta', 2)")
    expect(item.select(:label).take!.label).to eq("beta")
    expect(cache.fetch(:items).schema).to eq("tenant_b")
    expect(item.first!.code).to eq("B")
  end

  it "isolates simultaneous local paths on a shared pool" do
    pooled = ValueRecord::Adapter.from_config({dbname: connection.db, pool_size: 2},
      connector: ->(_) { TestSupport::TestDatabase.connect })
    shared = pooled.default_schema_cache
    ready = Queue.new
    release = Queue.new
    workers = ["SET LOCAL search_path TO tenant_a", "SET LOCAL search_path TO tenant_b"].map do |sql|
      Thread.new do
        pooled.transaction do
          pooled.execute(sql)
          ready << true
          release.pop
          3.times.map { shared.fetch(:items).schema }
        end
      end
    end
    2.times { expect(ready.pop(timeout: 5)).to be(true) }
    release.close
    expect(workers.map(&:value)).to eq([["tenant_a"] * 3, ["tenant_b"] * 3])
  ensure
    release&.close
    workers&.each(&:join)
    pooled&.close
  end

  it "runs only the prepared select on a warm read with the default path" do
    user = Class.new(ValueRecord::Record)
    user.table_name = :users
    user.adapter = adapter
    user.first
    allow(connection).to receive(:exec).and_call_original
    expect(connection).not_to receive(:exec_params)
    expect(connection).not_to receive(:prepare)
    expect(connection).to receive(:exec_prepared).once.and_call_original
    cache.fetch(:users)
    user.first
    expect(connection).not_to have_received(:exec)
  end
end
