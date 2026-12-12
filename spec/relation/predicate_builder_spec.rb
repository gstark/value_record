# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "support/test_database"
require "value_record"
require "value_record/relation"
require "value_record/relation/predicate_builder"
require "value_record/schema"

RSpec.describe ValueRecord::Relation::PredicateBuilder do
  describe "#build_from_hash" do
    let(:table) { ValueRecord::Arel::Table.new(:users) }
    let(:builder) { described_class.new(table, @metadata) }
    let(:users) { ValueRecord::Relation.new(Object, table:, predicate_builder: builder) }

    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection do |connection|
        TestSupport::Fixtures.seed!(connection)
        adapter = ValueRecord::Adapter.from_connection(connection)
        @metadata = ValueRecord::Schema::Introspector.new(adapter).inspect_table("users")
      end
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    def select_ids(relation)
      query = table.project(table[:id]).order(table[:id].asc)
      query.where(relation.where_clause.ast) unless relation.where_clause.empty?
      ValueRecord::Arel::Compiler.compile(query)
    end

    def execute(query)
      TestSupport::TestDatabase.with_connection do |connection|
        adapter = ValueRecord::Adapter.from_connection(connection)
        adapter.execute(query.sql, query.binds).rows.map(&:first)
      end
    end

    it "casts scalar values in hash order and serializes them for PostgreSQL" do
      relation = users.where(id: "044", first_name: "Alex", active: false, created_at: Time.utc(2025, 1, 3))
      typed = ValueRecord::Arel::Compiler.compile_with_bind_values(relation.where_clause.ast)
      expect(typed.sql).to eq(
        '"users"."id" = $1 AND "users"."first_name" = $2 AND "users"."active" = $3 AND "users"."created_at" = $4'
      )
      expect(typed.binds).to all(be_a(ValueRecord::Arel::BindValue))
      expect(typed.binds.map(&:name)).to eq(%i[id first_name active created_at])
      expect(typed.binds.map(&:value)).to eq([44, "Alex", false, Time.utc(2025, 1, 3)])
      expect(typed.binds.map { |bind| bind.type.type_name }).to eq(%i[bigint text boolean timestamptz])

      query = select_ids(relation)
      expect(query.binds).to eq(["44", "Alex", "f", "2025-01-03T00:00:00.000000Z"])
      expect(execute(query)).to eq([44])
    end

    it "uses the supplied registry to select the codec by column OID" do
      codec = ValueRecord::Types::IntegerCodec.new(:custom_id, bits: 16)
      registry = ValueRecord::Types::Registry.new.register(codec:, oid: 20)
      custom = described_class.new(table, @metadata, type_registry: registry)
      predicate = custom.build_from_hash(id: "42").first

      expect(predicate.right).to be_a(ValueRecord::Arel::Nodes::BindParam)
      expect(predicate.right.value.type).to equal(codec)
      expect { custom.build_from_hash(id: 32_768) }.to raise_error(ValueRecord::Types::RangeError)
    end

    it "distinguishes an empty hash from explicit NULL without resolving a bind codec" do
      untyped = described_class.new(table, @metadata, type_registry: ValueRecord::Types::Registry.new)
      relation = ValueRecord::Relation.new(Object, table:, predicate_builder: untyped)
      expect(untyped.build_from_hash({})).to eq([])
      all = select_ids(relation.where({}))
      expect(all.sql).not_to include("WHERE")
      expect(execute(all)).to eq([42, 43, 44, 45, 46])

      missing = select_ids(relation.where(email: nil))
      expect(missing.sql).to include('WHERE "users"."email" IS NULL')
      expect(missing.binds).to be_empty
      expect(execute(missing)).to eq([45])

      present = select_ids(relation.where.not("email" => nil))
      expect(present.sql).to include('WHERE "users"."email" IS NOT NULL')
      expect(present.binds).to be_empty
      expect(execute(present)).to eq([42, 43, 44, 46])
    end

    it "rejects unknown columns even for NULL predicates" do
      expect { users.where.not(missing: nil) }.to raise_error(ValueRecord::UnknownColumnError, /missing.*users/)
      expect { users.where("unknown" => 42) }.to raise_error(ArgumentError, /unknown.*users/)
    end

    it "requires nonempty String or Symbol keys" do
      [nil, 1, [:id]].each do |key|
        expect { users.where(key => 42) }.to raise_error(ArgumentError, /String or Symbol/)
      end
      ["", :""].each do |key|
        expect { users.where(key => nil) }.to raise_error(ArgumentError, /empty/)
      end
    end

    it "rejects duplicate columns after key normalization" do
      expect { users.where(:id => 42, "id" => 43) }.to raise_error(ArgumentError, /Duplicate column.*id/)
    end

    it "lets a registered handler build typed predicates before scalar casting" do
      builder.register_handler(Regexp, ->(attribute, pattern) {
        builder.build(attribute, pattern.source)
      })

      query = select_ids(users.where(first_name: /Alex/))
      expect(query.binds).to eq(["Alex"])
      expect(execute(query)).to eq([43, 44])
    end

    it "negates the whole hash as in Active Record and keeps the inactive Alex" do
      conditions = {first_name: "Alex", active: true}
      relation = users.where.not(conditions)
      expect(relation.where_clause).to eq(users.where(conditions).where_clause.invert)
      query = select_ids(relation)
      expect(query.sql).to include('WHERE NOT ("users"."first_name" = $1 AND "users"."active" = $2)')
      expect(query.binds).to eq(["Alex", "t"])
      expect(execute(query)).to eq([42, 44, 45, 46])
    end

    it "keeps bind positions across chained where and where.not with NULL" do
      query = select_ids(users.where(active: true).where.not(email: nil).where.not(id: 43))
      expect(query.sql).to include('WHERE "users"."active" = $1 AND "users"."email" IS NOT NULL AND "users"."id" != $2')
      expect(query.binds).to eq(["t", "43"])
      expect(execute(query)).to eq([42, 46])
    end

    it "rejects invalid scalars and unsupported values with the field name" do
      ["42-abc", [42], 42..44, {id: 42}, users].each do |value|
        expect { users.where(id: value) }.to raise_error(ValueRecord::Types::CastError, /bigint.*id/)
      end
      expect { users.where(active: "false") }.to raise_error(ValueRecord::Types::CastError, /boolean.*active/)
      expect { users.where(first_name: false) }.to raise_error(ValueRecord::Types::CastError, /text.*first_name/)
    end

    it "keeps a snapshot without changing or freezing caller values" do
      name = +"Alex"
      time = Time.utc(2025, 1, 2)
      conditions = {"first_name" => name, "created_at" => time}
      relation = users.where(conditions)
      expect(conditions).to eq("first_name" => "Alex", "created_at" => Time.utc(2025, 1, 2))
      expect(time).not_to be_frozen
      name.replace("Sam")
      conditions.clear

      expect(select_ids(relation).binds).to eq(["Alex", "2025-01-02T00:00:00.000000Z"])
    end
  end

  it "loads without pg, Rails, Active Record, Active Support or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/relation/predicate_builder"
      abort "Missing builder" unless defined?(ValueRecord::Relation::PredicateBuilder)
      forbidden = %w[PG Rails ActiveRecord ActiveModel ActiveSupport Arel Sequel]
      leaked = forbidden.select { |name| Object.const_defined?(name, false) }
      abort "Unexpected constants: #{leaked.inspect}" unless leaked.empty?
      features = $LOADED_FEATURES.grep(%r{/(?:pg|rails|active_record|active_model|active_support|sequel)(?:/|\.rb$)})
      abort "Unexpected features: #{features.inspect}" unless features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
