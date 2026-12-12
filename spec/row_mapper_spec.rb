# frozen_string_literal: true

require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/projection"
require "value_record/record"
require "value_record/row_mapper"
require "value_record/schema"

RSpec.describe ValueRecord::Projection do
  subject(:projection) { described_class.new("id" => 42, :email => nil) }

  it "distinguishes a selected NULL from an omitted column" do
    expect(projection).to be_frozen
    expect(projection.members).to eq([:id, :email]).and be_frozen
    expect(projection.to_h).to eq(id: 42, email: nil).and be_frozen
    expect(projection.id).to eq(42)
    expect(projection["id"]).to eq(42)
    expect(projection.key?(:email)).to be(true)
    expect(projection).to include("email")
    expect(projection.email).to be_nil
    expect(projection.fetch("email", "default")).to be_nil

    expect(projection.key?(:bio)).to be(false)
    expect(projection).not_to respond_to(:bio)
    expect { projection.bio }.to raise_error(NoMethodError)
    expect(projection[:bio]).to be_nil
    expect { projection.fetch(:bio) }.to raise_error(KeyError)
    expect(projection.fetch("bio", "default")).to eq("default")
    expect(projection.fetch("bio") { |key| key }).to eq(:bio)
  end

  it "copies and freezes nested values, including transformed hashes" do
    tags = [+"editor"]
    row = described_class.new(profile: {tags: tags})
    tags.first.clear
    expect(row.profile).to eq(tags: ["editor"]).and be_frozen
    expect(row.profile[:tags]).to be_frozen
    expect(row.profile[:tags].first).to be_frozen

    values = row.to_h { |key, value| [key.to_s, [value]] }
    expect(values).to eq("profile" => [row.profile]).and be_frozen
    expect(values.fetch("profile")).to be_frozen
  end

  it "deconstructs values in select order and slices selected keys" do
    expect(projection.deconstruct).to eq([42, nil]).and be_frozen
    expect(projection.deconstruct_keys(nil)).to equal(projection.to_h)
    expect(projection.deconstruct_keys([:email, :bio])).to eq(email: nil).and be_frozen
    expect { projection.deconstruct_keys(:id) }.to raise_error(TypeError)
  end

  it "compares, hashes and displays the selected attributes" do
    same = described_class.new(id: 42, email: nil)
    numeric = described_class.new(id: 42.0, email: nil)
    expect(projection).to eql(same)
    expect(projection.hash).to eq(same.hash)
    expect(projection).to eq(numeric)
    expect(projection).not_to eql(numeric)
    expect(projection).not_to eq(described_class.new(id: 42))
    expect(projection.inspect).to eq("#<ValueRecord::Projection id=42, email=nil>")
    expect(projection.to_s).to eq(projection.inspect)
  end

  it "cannot pass a record guard or expose persistence methods through aliases" do
    update = ->(record) { raise TypeError unless record.is_a?(ValueRecord::Record) }
    expect(projection).not_to be_a(ValueRecord::Record)
    expect { update.call(projection) }.to raise_error(TypeError)

    names = %i[save save! update update! destroy destroy! delete with changes changed? persisted? new_record?]
    row = described_class.new(names.to_h { |name| [name, 1] })
    names.each do |name|
      expect(row).not_to respond_to(name)
      expect { row.public_send(name) }.to raise_error(NoMethodError)
      expect(row.fetch(name)).to eq(1)
    end
  end
end

RSpec.describe ValueRecord::RowMapper do
  it "resolves unknown result types before reading any rows" do
    column = ValueRecord::Result::Column.new("mystery", 999_999, 0, -1)
    result = ValueRecord::Result.new([column], [], 0)
    expect { described_class.new.map(result) }.to raise_error(ValueRecord::Types::UnknownTypeError, /999999/)
  end

  it "validates the mode and requires a model and metadata in record mode" do
    expect { described_class.new(mode: :invalid) }.to raise_error(ArgumentError, /mode/)
    expect { described_class.new(mode: :record, model: ValueRecord::Record) }.to raise_error(ArgumentError, /table_metadata/)
    expect { described_class.new(mode: :record) }.to raise_error(ArgumentError, /model/)
  end

  it "uses result OIDs to decode raw values without a schema" do
    columns = [ValueRecord::Result::Column.new("total", 20, 0, -1), ValueRecord::Result::Column.new("active", 16, 0, -1)]
    result = ValueRecord::Result.new(columns, [["42", "f"], ["0", nil]], 2)
    rows = described_class.new.map(result)
    expect(rows).to all(be_instance_of(ValueRecord::Projection))
    expect(rows.map(&:deconstruct)).to eql([[42, false], [0, nil]])
  end

  it "rejects duplicate normalized labels before resolving unknown types" do
    columns = ["id", :id].map { |name| ValueRecord::Result::Column.new(name, 999_999, 0, -1) }
    result = ValueRecord::Result.new(columns, [], 0)
    expect { described_class.new.map(result) }.to raise_error(ValueRecord::DuplicateColumnError, /id/)
  end

  context "with PostgreSQL results" do
    let(:connection) { TestSupport::TestDatabase.connect }
    let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
    let(:cache) { ValueRecord::Schema::Cache.for_adapter(adapter) }
    let(:table) { cache.fetch(:users) }
    let(:model) { Class.new(ValueRecord::Record) }
    let(:mapper) { described_class.new(model:, table_metadata: table) }

    before(:context) { TestSupport::TestDatabase.setup! }
    before { TestSupport::Fixtures.seed!(connection) }
    after { connection.close }

    it "loads complete rows as frozen, clean persisted snapshots" do
      users = mapper.map(adapter.execute("SELECT * FROM users ORDER BY id"))
      expect(users).to be_frozen
      expect(users.map(&:to_h)).to eql(TestSupport::Fixtures.data.fetch(:users))
      users.each do |user|
        expect(user).to be_instance_of(model).and be_frozen
        expect(user).to be_persisted
        expect(user.changes).to eq({})
        expect(user.members).to eq(table.column_names)
        expect(user.created_at).to be_a(Time).and be_utc
        expect(user.updated_at).to be_a(Time).and be_utc
      end
      expect(model.primary_key).to eq(table.primary_key)
      expect(model.attribute_types.keys).to eq(table.column_names)
    end

    it "restores schema order without replacing matching explicit fields" do
      model.fields(*table.column_names, primary_key: :email)
      result = adapter.execute(<<~SQL)
        SELECT email, id, first_name, company_id, last_name, active, bio, lock_version, updated_at, created_at
        FROM users WHERE id = 42
      SQL
      user = mapper.map(result).first
      expect(user).to be_instance_of(model).and be_persisted
      expect(user.members).to eq(table.column_names)
      expect(user.to_h).to eql(TestSupport::Fixtures.data.fetch(:users).first)
      expect(user.changes).to be_empty
      expect(model.primary_key).to eq(:email)
      expect(model.attribute_types).to be_empty
    end

    it "keeps selected NULLs and omits unselected fields in partial rows" do
      rows = mapper.map(adapter.execute("SELECT id, email FROM users WHERE id = 45"))
      expect(rows).to be_frozen
      row = rows.first
      expect(row).to be_instance_of(ValueRecord::Projection).and be_frozen
      expect(row.id).to eql(45)
      expect(row.key?(:email)).to be(true)
      expect(row.email).to be_nil
      expect(row).not_to respond_to(:first_name)
      expect(row.key?(:last_name)).to be(false)
      expect(model).not_to be_schema_loaded
    end

    it "decodes grouped aggregates by result type in select order" do
      rows = mapper.map(adapter.execute(<<~SQL))
        SELECT company_id, COUNT(*) AS user_count FROM users GROUP BY company_id ORDER BY company_id
      SQL
      expect(rows).to all(be_instance_of(ValueRecord::Projection).and(be_frozen))
      expect(rows.first.members).to eq([:company_id, :user_count])
      expect(rows.map(&:deconstruct)).to eql([[1, 2], [2, 2], [nil, 1]])
    end

    it "uses the result type for an alias that changes a column's type" do
      row = mapper.map(adapter.execute("SELECT id::text AS id FROM users WHERE id = 42")).first
      expect(row.id).to eql("42")
    end

    it "projects extra columns and reports them in record mode" do
      result = adapter.execute("SELECT users.*, COUNT(*) OVER () AS total FROM users")
      row = mapper.map(result).first
      expect(row).to be_instance_of(ValueRecord::Projection)
      expect(row.members).to eq(table.column_names + [:total])
      expect(row.total).to eql(5)

      strict = described_class.new(model:, table_metadata: table, mode: :record)
      expect { strict.map(result) }.to raise_error(ValueRecord::IncompleteRecordError) do |error|
        expect(error.missing_columns).to be_empty
        expect(error.extra_columns).to eq([:total])
      end
    end

    it "rejects incomplete columns in record mode even without rows" do
      strict = described_class.new(model:, table_metadata: table, mode: :record)
      result = adapter.execute("SELECT id, email FROM users LIMIT 0")
      expect { strict.map(result) }.to raise_error(ValueRecord::IncompleteRecordError) do |error|
        expect(error.missing_columns).to eq(table.column_names - [:id, :email])
        expect(error.extra_columns).to be_empty
      end
    end

    it "allows forced projections of complete results without binding the model" do
      forced = described_class.new(model:, table_metadata: table, mode: :projection)
      result = adapter.execute("SELECT * FROM users WHERE id = 42")
      expect(forced.map(result).first).to be_instance_of(ValueRecord::Projection)
      expect(model).not_to be_schema_loaded
    end

    it "rejects duplicate join labels before mapping rows" do
      result = adapter.execute(<<~SQL)
        SELECT u.id, p.id, u.created_at, p.created_at FROM users u JOIN posts p ON p.user_id = u.id
      SQL
      expect { mapper.map(result) }.to raise_error(ValueRecord::DuplicateColumnError, /id.*created_at/) do |error|
        expect(error.duplicates).to eq(%w[id created_at])
      end
    end

    it "reads the schema once and runs no SQL while mapping five users" do
      result = adapter.execute("SELECT * FROM users ORDER BY id")
      expect(adapter.count_queries(include_schema: true) { 2.times { cache.fetch(:users) } }).to eq(1)
      users = nil
      queries = adapter.count_queries(include_schema: true) { users = mapper.map(result) }
      expect(queries).to eq(0)
      expect(users.map(&:id)).to eq([42, 43, 44, 45, 46])
    end

    it "looks up each selected codec once per result and skips unused columns" do
      registry = instance_double(ValueRecord::Types::Registry)
      codecs = ValueRecord::Types.default_registry
      expect(registry).to receive(:for_column).with(table.column!(:id)).once.and_return(codecs.resolve!(:bigint))
      expect(registry).to receive(:resolve!).with(oid: 25).once.and_return(codecs.resolve!(:text))
      result = adapter.execute("SELECT id, upper(first_name) AS name FROM users ORDER BY id")
      rows = described_class.new(model:, table_metadata: table, registry:).map(result)
      expect(rows.map(&:name)).to eq(%w[SAM ALEX ALEX ARI JO])
    end

    it "requires the exact set of column names even when the count matches" do
      result = adapter.execute(<<~SQL)
        SELECT id, company_id, first_name, last_name, email AS contact, active, lock_version, bio, created_at, updated_at
        FROM users WHERE id = 42
      SQL
      row = mapper.map(result).first
      expect(row).to be_instance_of(ValueRecord::Projection)
      expect(row.contact).to eq("sam@example.com")
      strict = described_class.new(model:, table_metadata: table, mode: :record)
      expect { strict.map(result) }.to raise_error(ValueRecord::IncompleteRecordError) do |error|
        expect(error.missing_columns).to eq([:email])
        expect(error.extra_columns).to eq([:contact])
      end
    end

    describe "#map_pg_result C decoder parity" do
      it "preserves CastError on PostgreSQL infinity timestamps, infinity dates, BC dates, and non-ISO DateStyle" do
        proj_mapper = described_class.new(mode: :projection)

        expect do
          adapter.execute_raw("SELECT 'infinity'::timestamptz AS ts") { |pg| proj_mapper.map_pg_result(pg) }
        end.to raise_error(ValueRecord::Types::CastError)

        expect do
          adapter.execute_raw("SELECT 'infinity'::date AS d") { |pg| proj_mapper.map_pg_result(pg) }
        end.to raise_error(ValueRecord::Types::CastError)

        expect do
          adapter.execute_raw("SELECT '0044-03-15 00:00:00 BC'::timestamp AS ts") { |pg| proj_mapper.map_pg_result(pg) }
        end.to raise_error(ValueRecord::Types::CastError)

        adapter.transaction do
          adapter.execute("SET LOCAL DateStyle = 'Postgres, MDY'")
          expect do
            adapter.execute_raw("SELECT '2025-01-15 12:00:00+00'::timestamptz AS ts") { |pg| proj_mapper.map_pg_result(pg) }
          end.to raise_error(ValueRecord::Types::CastError)
          expect do
            adapter.execute_raw("SELECT '2025-01-15'::date AS d") { |pg| proj_mapper.map_pg_result(pg) }
          end.to raise_error(ValueRecord::Types::CastError)
        end
      end

      it "honors custom registry codecs and model attribute_types overrides instead of bypassing them" do
        upcase_text = Class.new(ValueRecord::Types::Codec) do
          def convert(value)
            value.is_a?(String) ? value.upcase : nil
          end
        end.new(:text)

        custom_registry = ValueRecord::Types.default_registry.register(codec: upcase_text, type_name: :text, oid: 25)
        custom_mapper = described_class.new(model:, table_metadata: table, registry: custom_registry, mode: :record)
        rows = adapter.execute_raw("SELECT * FROM users WHERE id = 42") { |pg| custom_mapper.map_pg_result(pg) }
        expect(rows.first.first_name).to eq("SAM").and be_frozen

        override_model = Class.new(ValueRecord::Record) do
          fields(*%i[id company_id first_name last_name email active lock_version bio created_at updated_at])
          attribute_types first_name: upcase_text
        end
        override_mapper = described_class.new(model: override_model, table_metadata: table, mode: :record)
        override_rows = adapter.execute_raw("SELECT * FROM users WHERE id = 42") { |pg| override_mapper.map_pg_result(pg) }
        expect(override_rows.first.first_name).to eq("SAM").and be_frozen
      end

      it "hydrates reordered full-column selects in canonical table_metadata order and leaves borrowed connections untouched" do
        reordered = adapter.execute_raw(<<~SQL) { |pg| mapper.map_pg_result(pg) }
          SELECT email, id, last_name, first_name, company_id, active, lock_version, bio, updated_at, created_at
          FROM users WHERE id = 42
        SQL
        expect(reordered.first).to be_instance_of(model).and be_frozen
        expect(reordered.first.members).to eq(table.column_names)
        expect(reordered.first.email).to eq("sam@example.com").and be_frozen
        expect(reordered.first.created_at).to be_utc.and be_frozen

        TestSupport::TestDatabase.connect do |conn|
          original_map = conn.type_map_for_results
          borrowed = ValueRecord::Adapter.from_connection(conn)
          borrowed.execute_raw("SELECT * FROM users WHERE id = 42") { |pg| mapper.map_pg_result(pg) }
          expect(conn.type_map_for_results).to equal(original_map)
        end
      end
    end
  end
end
