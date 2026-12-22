# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/test_database"
require "value_record"
require "value_record/persistence"
require "value_record/querying"
require "value_record/record"

RSpec.describe ValueRecord::Persistence, "bulk inserts" do
  it "loads the bulk API without pg, Rails, ActiveRecord, ActiveSupport or Sequel", :isolation do
    script = <<~'RUBY'
      model = Class.new { extend ValueRecord::Persistence }
      abort "Missing bulk API" unless model.insert_all([]).empty? && model.insert_all!([]).empty?
      forbidden = %w[pg rails activerecord activemodel activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record/persistence", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  def with_users
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection do |connection|
      adapter = ValueRecord::Adapter.from_connection(connection)
      yield build_model(adapter, :users), adapter, connection
    end
  end

  def build_model(adapter, table)
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Persistence

      self.table_name = table
      self.adapter = adapter
    end
  end

  it "returns an immutable empty result without loading the schema or starting a transaction" do
    with_users do |users, adapter|
      capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
        [users.insert_all([]), users.insert_all!([])]
      end

      expect(capture.events).to be_empty
      capture.result.each do |result|
        expect(result).to be_a(ValueRecord::BulkInsertResult).and be_frozen
        expect(result.inserted_count).to eq(0)
        expect(result.count).to eq(0)
        expect(result).to be_empty
        expect(result.rows).to eq([]).and be_frozen
      end
    end
  end

  it "binds rows in the first row's column order and returns typed primary keys in one insert" do
    with_users do |users, adapter, connection|
      name = +"O'Reilly $1"
      rows = [{first_name: name, last_name: "B", email: nil},
        {"email" => "c@example.com", "last_name" => "D", "first_name" => "C"}]
      capture = adapter.capture_queries { users.insert_all!(rows) }

      expect(capture.events.map(&:category)).to eq([:insert])
      expect(capture.events.first.sql).to eq(
        'INSERT INTO "users" ("first_name", "last_name", "email") SELECT * FROM unnest($1::text[], $2::text[], $3::text[]) RETURNING "id"'
      )
      expect(capture.events.first.bind_count).to eq(3)
      expect(capture.result.inserted_count).to eq(2)
      expect(capture.result.rows).to eq([{id: 1}, {id: 2}]).and be_frozen
      expect(capture.result.rows).to all(be_frozen)
      expect(rows).not_to be_frozen
      expect(rows.first).not_to be_frozen
      expect(name).not_to be_frozen
      expect(connection.exec("SELECT first_name, last_name, email FROM users ORDER BY id").values)
        .to eq([["O'Reilly $1", "B", nil], ["C", "D", "c@example.com"]])
    end
  end

  def user(email)
    {first_name: "Ada", last_name: "Lee", email:}
  end

  it "skips existing and repeated unique values and returns only inserted rows" do
    with_users do |users, adapter|
      users.create!(user("existing"))
      rows = %w[existing new new other].map { |email| user(email) }
      capture = adapter.capture_queries { users.insert_all(rows, returning: [:id, "email"]) }

      expect(capture.events.size).to eq(1)
      expect(capture.events.first.sql).to end_with('ON CONFLICT DO NOTHING RETURNING "id", "email"')
      expect(capture.result.count).to eq(2)
      expect(capture.result.rows).to eq([{id: 3, email: "new"}, {id: 5, email: "other"}])
      expect(capture.result.rows.first.fetch(:email)).to be_frozen

      skipped = users.insert_all(rows)
      expect(skipped).to be_empty
      expect(skipped.rows).to be_empty
    end
  end

  it "counts inserts without RETURNING for false, an empty list, or a keyless default" do
    with_users do |users, adapter, connection|
      adapter.transaction do
        connection.exec("CREATE TABLE bulk_events (name text)")
        events = build_model(adapter, :bulk_events)
        capture = adapter.capture_queries do
          [
            users.insert_all([user("one"), user("one")], returning: false),
            users.insert_all!([user("two")], returning: []),
            events.insert_all!([{name: "event"}])
          ]
        end
        expect(capture.events.map(&:sql)).to all(satisfy { |sql| !sql.include?("RETURNING") })
        capture.result.each do |result|
          expect(result.count).to eq(1)
          expect(result).not_to be_empty
          expect(result.rows).to eq([]).and be_frozen
        end
        raise ValueRecord::Rollback
      end
    end
  end

  it "returns frozen persisted snapshots with defaults for :* and true" do
    with_users do |users, adapter|
      [:*, true].each do |mode|
        capture = adapter.capture_queries { users.insert_all!([user(nil).merge(lock_version: "7")], returning: mode) }
        expect(capture.events.size).to eq(1)
        expect(capture.events.first.sql).to end_with("RETURNING *")
        record = capture.result.rows.fetch(0)
        expect(record).to be_an_instance_of(users).and be_persisted.and be_frozen
        expect(record.changes).to eq({})
        expect(record.email).to be_nil
        expect(record.active).to be(true)
        expect(record.lock_version).to eq(7)
        expect(record.created_at).to be_a(Time).and be_frozen
      end
    end
  end

  it "splits five rows into three inserts with ordered results and fresh placeholders" do
    with_users do |users, adapter|
      rows = Array.new(5) { |i| user("user#{i}") }
      capture = adapter.capture_queries { users.insert_all!(rows, batch_size: 2, returning: :id) }
      expect(capture.events.map(&:category)).to eq([:insert, :insert, :insert])
      expect(capture.events.map(&:bind_count)).to eq([3, 3, 3])
      expect(capture.result.count).to eq(5)
      expect(capture.result.rows).to eq((1..5).map { |id| {id:} })
    end
  end

  it "rolls back previous batches on a strict conflict and keeps values out of error messages" do
    with_users do |users, adapter, connection|
      secret = "private@example.com"
      rows = ["one", secret, "three", secret, "five"].map { |email| user(email) }
      capture = adapter.capture_queries(include_transactions: true) do
        expect { users.insert_all!(rows, batch_size: 2) }.to raise_error(ValueRecord::UniqueViolation) do |error|
          expect(error.message).not_to include(secret)
        end
      end
      expect(capture.application_events.map(&:failed?)).to eq([false, true])
      expect(connection.exec("SELECT id FROM users").values).to be_empty
      expect(capture.transaction_events.map(&:sql)).to eq(%w[BEGIN ROLLBACK])
    end
  end

  it "inserts wide scalar tables in one unnest query and caps VALUES fallback batches at 65,535 parameters" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        row = (1..255).to_h { |i| ["col#{i}", i] }
        columns = row.keys.map { |name| "#{name} integer" }.join(", ")
        connection.exec("CREATE TABLE wide_rows (#{columns})")
        wide = build_model(adapter, :wide_rows)
        [nil, 500].each do |batch_size|
          capture = adapter.capture_queries { wide.insert_all!(Array.new(258, row), batch_size:) }
          expect(capture.events.map(&:bind_count)).to eq([255])
          expect(capture.result.count).to eq(258)
        end

        array_row = (1..254).to_h { |i| ["col#{i}", i] }.merge("tags" => ["a"])
        array_columns = (1..254).map { |i| "col#{i} integer" }.join(", ") + ", tags text[]"
        connection.exec("CREATE TABLE wide_array_rows (#{array_columns})")
        wide_array = build_model(adapter, :wide_array_rows)
        capture = adapter.capture_queries { wide_array.insert_all!(Array.new(258, array_row)) }
        expect(capture.events.map(&:bind_count)).to eq([65_535, 255])
        expect(capture.result.count).to eq(258)
        raise ValueRecord::Rollback
      end
    end
  end

  it "inserts each empty hash with DEFAULT VALUES and returns generated UUID keys" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        connection.exec("CREATE TABLE documents (token uuid PRIMARY KEY DEFAULT gen_random_uuid())")
        documents = build_model(adapter, :documents)
        capture = adapter.capture_queries(include_transactions: true) { documents.insert_all([{}, {}]) }
        expect(capture.transaction_events).to be_empty
        expect(capture.events.map(&:bind_count)).to eq([0, 0])
        expect(capture.events.map(&:sql)).to all(eq('INSERT INTO "documents" DEFAULT VALUES ON CONFLICT DO NOTHING RETURNING "token"'))
        expect(capture.result.count).to eq(2)
        tokens = capture.result.rows.map { |row| row.fetch(:token) }
        expect(tokens.uniq.size).to eq(2)
        expect(tokens).to all(match(/\A[0-9a-f-]{36}\z/).and(be_frozen))
        raise ValueRecord::Rollback
      end
    end
  end

  it "validates row shapes, normalized keys and batch sizes before issuing SQL" do
    with_users do |users, adapter|
      capture = adapter.capture_queries(include_transactions: true) do
        [nil, {}, "row"].each do |input|
          expect { users.insert_all(input) }.to raise_error(ArgumentError, /Array/)
        end
        [0, -1, false, "2", 1.5].each do |size|
          expect { users.insert_all!([user(nil)], batch_size: size) }.to raise_error(ArgumentError, /batch_size/)
        end
        expect { users.insert_all([user(nil), nil]) }.to raise_error(ArgumentError, /Hash/)
        expect { users.insert_all([{123 => "invalid"}]) }.to raise_error(ArgumentError, /String or Symbol/)
        expect { users.insert_all!([{"" => "invalid"}]) }.to raise_error(ArgumentError, /empty/)
        expect { users.insert_all!([{:email => "one", "email" => "two"}]) }.to raise_error(ArgumentError, /Duplicate.*email/)
        expect { users.insert_all([user(nil), {first_name: "A", last_name: "B", bio: "C"}], batch_size: 1) }
          .to raise_error(ArgumentError, /missing.*email.*extra.*bio/i)
        expect { users.insert_all!([{}, {email: nil}]) }.to raise_error(ArgumentError, /extra.*email/i)
      end
      expect(capture.events).to be_empty
    end
  end

  it "rejects unknown, generated and invalid returning columns before inserting" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        connection.exec(<<~SQL)
          CREATE TABLE generated_entries (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            name text,
            upper_name text GENERATED ALWAYS AS (upper(name)) STORED
          )
        SQL
        entries = build_model(adapter, :generated_entries)
        entries.schema_cache.fetch(:generated_entries)
        capture = adapter.capture_queries(include_schema: true, include_transactions: true) do
          expect { entries.insert_all([{unknown: 1}]) }.to raise_error(ArgumentError, /Unknown column :unknown/)
          expect { entries.insert_all!([{id: 10}]) }.to raise_error(ArgumentError, /GENERATED ALWAYS AS IDENTITY.*id/)
          expect { entries.insert_all([{upper_name: "X"}]) }.to raise_error(ArgumentError, /generated.*upper_name/)
          [[:name, :missing], [:id, "id"], 1, [nil], ""].each do |returning|
            expect { entries.insert_all!([{name: "item"}], returning:) }.to raise_error(ArgumentError)
          end
        end
        expect(capture.events).to be_empty
        result = entries.insert_all!([{name: "item"}], returning: [:id, :upper_name])
        expect(result.rows).to eq([{id: 1, upper_name: "ITEM"}])
        raise ValueRecord::Rollback
      end
    end
  end

  it "reports missing adapter and table configuration consistently with create!" do
    with_users do |_, adapter|
      model = Class.new(ValueRecord::Record) { extend ValueRecord::Persistence }
      expect { model.insert_all([{}]) }.to raise_error(ValueRecord::ConfigurationError, /adapter/)
      model.adapter = adapter
      expect { model.insert_all!([{}]) }.to raise_error(ValueRecord::ConfigurationError, /table_name/)
    end
  end

  it "validates every batch before the first insert without changing the input" do
    with_users do |users, adapter|
      secret = +"not-an-integer"
      rows = [user(nil).merge(lock_version: 1), user(nil).merge(lock_version: secret)]
      capture = adapter.capture_queries(include_transactions: true) do
        expect { users.insert_all!(rows, batch_size: 1) }.to raise_error(ValueRecord::Types::CastError) do |error|
          expect(error.field).to eq(:lock_version)
          expect(error.message).not_to include(secret)
        end
      end
      expect(capture.events).to be_empty
      expect(rows.last.fetch(:lock_version)).to equal(secret)
      expect(secret).not_to be_frozen
      expect(rows.last).not_to be_frozen
      expect(rows).not_to be_frozen
    end
  end

  it "skips conflicts across batches and joins the caller's transaction" do
    with_users do |users, adapter, connection|
      capture = adapter.capture_queries(include_transactions: true) do
        adapter.transaction do
          result = users.insert_all(%w[first second first third].map { |email| user(email) }, batch_size: 2)
          expect(result.count).to eq(3)
          expect(result.rows).to eq([{id: 1}, {id: 2}, {id: 4}])
          raise ValueRecord::Rollback
        end
      end
      expect(capture.application_events.map(&:affected_rows)).to eq([2, 1])
      expect(capture.transaction_events.map(&:sql)).to eq(%w[BEGIN ROLLBACK])
      expect(connection.exec("SELECT id FROM users").values).to be_empty
    end
  end

  it "quotes literal column names and returns deeply frozen typed values without freezing input" do
    with_users do |_, adapter, connection|
      adapter.transaction do
        connection.exec('CREATE TABLE bulk_payloads ("*" jsonb, "display""name" text)')
        schema = connection.exec("SELECT current_schema()").getvalue(0, 0)
        payloads = build_model(adapter, "#{schema}.bulk_payloads")
        label = +"tag"
        payload = {tags: [label]}
        result = payloads.insert_all!([{"*" => payload, 'display"name' => "name"}], returning: ["*"])
        expect(result.rows).to eq([{"*": {"tags" => ["tag"]}}])
        tags = result.rows.first.fetch(:*).fetch("tags")
        expect(tags).to be_frozen
        expect(tags.first).to be_frozen
        expect(payload).not_to be_frozen
        expect(payload.fetch(:tags)).not_to be_frozen
        expect(label).not_to be_frozen
        raise ValueRecord::Rollback
      end
    end
  end

  it "rolls back non-conflict errors even when skipping duplicates without RETURNING" do
    with_users do |users, _, connection|
      rows = [user("first"), user("second").merge(last_name: nil)]
      expect { users.insert_all(rows, batch_size: 1, returning: false) }.to raise_error(ValueRecord::NotNullViolation)
      expect(connection.exec("SELECT id FROM users").values).to be_empty
    end
  end

  it "uses the model registry to encode binds and decode selected columns" do
    with_users do |users, _, connection|
      codec = Class.new(ValueRecord::Types::TextCodec) do
        def deserialize(value, field: nil)
          super&.downcase
        end

        private

        def encode(value)
          value.upcase
        end
      end.new(:text)
      users.type_registry = ValueRecord::Types.default_registry.register(codec:, oid: 25)
      result = users.insert_all!([user("Mixed").merge(id: 99)], returning: [:id, :email])
      expect(connection.exec("SELECT email FROM users").values).to eq([["MIXED"]])
      expect(result.rows).to eq([{id: 99, email: "mixed"}])
    end
  end
end
