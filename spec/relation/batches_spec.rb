# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation::Batches do
  it "loads the batch finders without pg, Rails or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record"
      abort unless ValueRecord::Relation < ValueRecord::Relation::Batches
      abort unless ValueRecord::Record.respond_to?(:find_in_batches) && ValueRecord::Record.respond_to?(:find_each)
      abort if defined?(PG) || defined?(::Arel)
      abort if $LOADED_FEATURES.grep(%r{/(pg|rails|active_?record|active_?model|active_?support|sequel)(/|\.rb|-)}).any?
    RUBY
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  describe "PostgreSQL iteration" do
    let(:ids) { [10, 15, 22, 23, 40, 51, 60, 77, 88, 95, 100] }
    let(:companies) do
      model = Class.new(ValueRecord::Record)
      model.table_name = :companies
      model.adapter = @adapter
      model
    end

    before(:context) { TestSupport::TestDatabase.setup! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @adapter = ValueRecord::Adapter.from_connection(connection)
        example.run
      ensure
        connection.exec("DELETE FROM companies")
      end
    end

    before do
      @adapter.execute(<<~SQL)
        INSERT INTO companies (id, name, slug, active)
        SELECT id, 'Company ' || id, lpad(id::text, 3, '0'), id % 2 = 0
        FROM unnest(ARRAY[#{ids.reverse.join(", ")}]) AS id
      SQL
    end

    {asc: ">", desc: "<"}.each do |order, operator|
      it "visits each key once in #{order} order with one bounded query per batch" do
        capture = @adapter.capture_queries { companies.find_in_batches(batch_size: 3, order:).to_a }
        batches = capture.result
        expect(batches.map(&:size)).to eq([3, 3, 3, 2])
        expect(batches).to all(be_instance_of(Array).and(be_frozen))
        expect(batches.flatten).to all(be_instance_of(companies).and(be_frozen))
        expect(batches.first.first.name).to be_frozen
        expect(batches.flatten.map(&:id)).to eq((order == :asc) ? ids : ids.reverse)

        sql = capture.application_events.map(&:sql)
        expect(sql.size).to eq(4)
        expect(sql).to all(end_with(%(ORDER BY "companies"."id" #{order.upcase} LIMIT 3)))
        expect(sql.first).not_to include("WHERE")
        expect(sql.drop(1)).to all(include(%(WHERE "companies"."id" #{operator} $1 ORDER BY)))
        expect(sql.join).not_to include("OFFSET")
      end
    end

    it "includes both endpoints and casts bounds through the key codec" do
      expect(companies.find_each(start: "022", finish: 77, batch_size: 2).map(&:id)).to eq(ids[2..7])
      expect(companies.find_each(start: 77, finish: 22, batch_size: 2, order: :desc).map(&:id)).to eq(ids[2..7].reverse)
      expect(companies.find_each(start: 40, finish: 40).map(&:id)).to eq([40])
      expect(companies.find_each(start: 89).map(&:id)).to eq([95, 100])
      expect(companies.find_each(finish: 89, order: :desc).map(&:id)).to eq([100, 95])
    end

    it "returns no rows for inverted bounds in either direction" do
      expect(companies.find_each(start: 77, finish: 22).to_a).to be_empty
      expect(companies.find_in_batches(start: 22, finish: 77, order: :desc).to_a).to be_empty
    end

    it "preserves filters and caps each query at the remaining relation limit" do
      scope = companies.where(active: true).limit(5)
      original = scope.to_sql
      capture = @adapter.capture_queries { scope.find_in_batches(batch_size: 2).to_a }
      expect(capture.result.map { |batch| batch.map(&:id) }).to eq([[10, 22], [40, 60], [88]])
      expect(capture.events.map(&:sql).map { |sql| sql[/LIMIT \d+/] }).to eq(["LIMIT 2", "LIMIT 2", "LIMIT 1"])
      expect(scope.to_sql).to eq(original)
      expect(@adapter.count_queries { scope.limit(4).find_each(batch_size: 2).to_a }).to eq(2)
    end

    it "skips even schema queries for empty scopes" do
      count = @adapter.count_queries(include_schema: true) do
        expect(companies.none.find_each.to_a).to be_empty
        expect(companies.limit(0).find_in_batches.to_a).to be_empty
      end
      expect(count).to eq(0)
    end

    it "keeps partial projections frozen and uses the configured text key" do
      companies.primary_key = :slug
      scope = companies.select(:slug, :name)
      rows = scope.find_each(start: "015", finish: "051", batch_size: 2).to_a
      expect(rows).to all(be_instance_of(ValueRecord::Projection).and(be_frozen))
      expect(rows.map(&:slug)).to eq(%w[015 022 023 040 051])
      expect(rows.first.members).to eq([:slug, :name])
      expect(rows.first.slug).to be_frozen
    end

    it "discovers a UUID key and freezes nested projection values" do
      @adapter.transaction do
        @adapter.execute(<<~SQL)
          CREATE TABLE batch_entries (code uuid PRIMARY KEY, details jsonb, name text)
        SQL
        @adapter.execute(<<~SQL)
          INSERT INTO batch_entries (code, details)
          SELECT md5(id::text)::uuid, jsonb_build_object('tags', jsonb_build_array(slug)) FROM companies
        SQL
        companies.table_name = :batch_entries
        scope = companies.select(:code, :details)
        expected = @adapter.execute("SELECT code FROM batch_entries ORDER BY code").rows.flatten
        capture = @adapter.capture_queries(include_schema: true) do
          scope.find_each(start: expected[1], finish: expected[6], batch_size: 2)
        end
        expect(capture.count).to eq(0)
        rows = capture.result.to_a
        expect(rows.map(&:code)).to eq(expected[1..6])
        expect(rows.first.details).to be_frozen
        expect(rows.first.details.fetch("tags")).to be_frozen
        expect(rows.first.details.fetch("tags").first).to be_frozen
        raise ValueRecord::Rollback
      end
    end

    it "creates lazy enumerators without loading schema or reading rows" do
      capture = @adapter.capture_queries(include_schema: true) do
        [companies.find_each(start: 22), companies.find_in_batches(batch_size: 3)]
      end
      expect(capture.events).to be_empty
      expect(capture.result).to all(be_a(Enumerator))
      records, batches = capture.result
      first = @adapter.capture_queries { records.next }
      expect(first.result.id).to eq(22)
      expect(first.events.map(&:sql)).to contain_exactly(end_with("LIMIT 1000"))
      expect(@adapter.count_queries { expect(batches.next.map(&:id)).to eq(ids.first(3)) }).to eq(1)
    end

    it "fetches only the batches consumed by with_index, take or first" do
      records = companies.find_each(batch_size: 3)
      capture = @adapter.capture_queries { records.with_index.take(4) }
      expect(capture.result.map { |row, index| [row.id, index] }).to eq(ids.first(4).each_with_index.to_a)
      expect(capture.count).to eq(2)
      expect(@adapter.count_queries { companies.find_in_batches(batch_size: 3).first }).to eq(1)
      expect(records.map(&:id)).to eq(ids)
    end

    it "stops on break without prefetching another batch" do
      records = @adapter.capture_queries do
        companies.find_each(batch_size: 3) { |row| break row.id if row.id == 22 }
      end
      expect(records.result).to eq(22)
      expect(records.count).to eq(1)
      batches = @adapter.capture_queries do
        companies.find_in_batches(batch_size: 3) { |batch| break batch.size }
      end
      expect(batches.result).to eq(3)
      expect(batches.count).to eq(1)
    end

    %i[find_each find_in_batches].each do |method|
      it "rejects invalid #{method} options before returning an enumerator or fetching schema" do
        count = @adapter.count_queries(include_schema: true) do
          [0, -1, 1.5, "2", true, nil].each do |size|
            expect { companies.public_send(method, batch_size: size) }.to raise_error(ArgumentError, /batch_size/)
          end
          [:other, "asc", [:desc], nil].each do |order|
            expect { companies.public_send(method, order:) }.to raise_error(ArgumentError, /order/)
          end
          expect { companies.public_send(method, start: [1]) }.to raise_error(ArgumentError, /start/)
          expect { companies.public_send(method, finish: 1..2) }.to raise_error(ArgumentError, /finish/)
          expect { companies.public_send(method, batch_size: 0) {} }.to raise_error(ArgumentError, /batch_size/)
        end
        expect(count).to eq(0)
      end

      it "rejects existing order, offset and an explicitly missing key for #{method} before SQL" do
        count = @adapter.count_queries(include_schema: true) do
          expect { companies.order(:id).public_send(method) }.to raise_error(ArgumentError, /order/i)
          expect { companies.offset(0).public_send(method) }.to raise_error(ArgumentError, /offset/i)
          companies.primary_key = false
          expect { companies.public_send(method) }.to raise_error(ValueRecord::MissingPrimaryKeyError)
        end
        expect(count).to eq(0)
      end

      it "validates #{method} against cached key metadata before returning an enumerator" do
        companies.table_metadata
        count = @adapter.count_queries(include_schema: true) do
          expect { companies.select(:name).public_send(method) }.to raise_error(ArgumentError, /select.*primary key/i)
          expect { companies.select(name: :id).public_send(method) }.to raise_error(ArgumentError, /select.*primary key/i)
          expect { companies.public_send(method, start: "abc") }.to raise_error(ValueRecord::Types::CastError)
          expect { companies.public_send(method, finish: 1.2) }.to raise_error(ValueRecord::Types::CastError)
        end
        expect(count).to eq(0)
      end
    end

    it "rejects a boolean key before issuing a data query" do
      companies.primary_key = :active
      count = @adapter.count_queries do
        expect { companies.find_each.to_a }.to raise_error(ArgumentError, /primary key.*bool/i)
        expect { companies.find_in_batches }.to raise_error(ArgumentError, /primary key.*bool/i)
      end
      expect(count).to eq(0)
    end

    it "rejects composite, missing and unsupported database keys before reading rows" do
      @adapter.transaction do
        @adapter.execute("CREATE TABLE compound_keys (a int, b int, PRIMARY KEY (a, b))")
        @adapter.execute("CREATE TABLE no_keys (a int)")
        @adapter.execute("CREATE TABLE opaque_keys (a bytea PRIMARY KEY)")
        count = @adapter.count_queries do
          companies.table_name = :compound_keys
          expect { companies.find_each.first }.to raise_error(ArgumentError, /primary key/i)
          companies.table_name = :no_keys
          expect { companies.find_in_batches.first }.to raise_error(ValueRecord::MissingPrimaryKeyError)
          companies.table_name = :opaque_keys
          expect { companies.find_each.first }.to raise_error(ArgumentError, /primary key.*bytea/i)
        end
        expect(count).to eq(0)
        raise ValueRecord::Rollback
      end
    end

    def read_during_writes
      rows = []
      companies.find_in_batches(batch_size: 3) do |batch|
        rows.concat(batch)
        next unless rows.size == 3

        TestSupport::TestDatabase.with_connection do |writer|
          writer.exec(<<~SQL)
            DELETE FROM companies WHERE id IN (10, 40);
            INSERT INTO companies (id, name, slug) VALUES (12, 'Behind', '012'), (30, 'Ahead', '030');
            UPDATE companies SET name = 'Changed' WHERE id IN (15, 51);
          SQL
        end
      end
      rows
    end

    it "sees committed changes ahead of the cursor and leaves earlier snapshots unchanged" do
      rows = read_during_writes
      expect(rows.map(&:id)).to eq([10, 15, 22, 23, 30, 51, 60, 77, 88, 95, 100])
      expect(rows[1].name).to eq("Company 15")
      expect(rows[5].name).to eq("Changed")
    end

    it "keeps one snapshot across batches inside a repeatable read transaction" do
      rows = @adapter.transaction(isolation: :repeatable_read) { read_during_writes }
      expect(rows.map(&:id)).to eq(ids)
      expect(rows[5].name).to eq("Company 51")
      expect(companies.find(51).name).to eq("Changed")
    end

    it "reads one page at a time and keeps only one cursor predicate as the scan grows" do
      events = []
      @adapter.with_subscriber(->(event) { events << event if event.application? }) do
        companies.where(active: true).find_in_batches(batch_size: 1, finish: 100).with_index do |batch, index|
          expect(batch.size).to eq(1)
          expect(events.size).to eq(index + 1)
          expect(events.last.bind_count).to eq(index.zero? ? 2 : 3)
        end
      end
      expect(events.size).to eq(6)
    end

    it "allows earlier batches and their records to be collected during iteration" do
      live = ObjectSpace::WeakMap.new
      companies.find_in_batches(batch_size: 1) do |batch|
        live[batch] = true
        live[batch.first] = true
        next unless batch.first.id == ids.last

        GC.start
        # WeakMap#size can include cleared entries until the map is traversed.
        expect(live.keys.size).to be < ids.size
      end
    end

    it "rejects projections without a declared primary key before loading the schema" do
      companies.primary_key = :slug
      count = @adapter.count_queries(include_schema: true) do
        expect { companies.select(:id).find_each }.to raise_error(ArgumentError, /select.*primary key/i)
        expect { companies.select(:id).find_in_batches {} }.to raise_error(ArgumentError, /select.*primary key/i)
      end
      expect(count).to eq(0)
    end
  end
end
