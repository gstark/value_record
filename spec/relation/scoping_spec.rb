# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"
require "support/fixtures"
require "value_record"
require "value_record/scoping"

RSpec.describe ValueRecord::Scoping do
  let(:user) do
    Class.new(ValueRecord::Record) do
      extend ValueRecord::Querying
      extend ValueRecord::Scoping

      table_name :users
    end
  end

  context "with PostgreSQL" do
    before(:context) do
      TestSupport::TestDatabase.setup!
      TestSupport::TestDatabase.with_connection { |connection| TestSupport::Fixtures.seed!(connection) }
    end

    after(:context) { TestSupport::TestDatabase.reset! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        user.adapter = ValueRecord::Adapter.from_connection(connection)
        user.table_metadata
        example.run
      end
    end

    it "registers and builds a frozen scope without SQL" do
      queries = user.adapter.count_queries(include_schema: true) do
        user.scope :active, -> { where(active: true) }
        expect(user.active).to be_a(ValueRecord::Relation).and be_frozen
        expect(user.none.active.to_a).to eq([])
      end
      expect(queries).to eq(0)
      expect(user.active.order(:id).to_a.map(&:id)).to eq([42, 43, 45, 46])
    end

    it "forwards positional and keyword arguments on the class and the relation" do
      user.scope :active, -> { where(active: true) }
      user.scope :recent, ->(n) { order(id: :desc).limit(n) }
      user.scope :matching, ->(active:, company_id:) { where(active:, company_id:) }

      expect(user.recent(2).to_a.map(&:id)).to eq([46, 45])
      expect(user.active.recent(2).to_a.map(&:id)).to eq([46, 45])
      expect(user.matching(active: true, company_id: 1).order(:id).to_a.map(&:id)).to eq([42, 43])
      expect(user.active.matching(active: true, company_id: 2).to_a.map(&:id)).to eq([45])
      expect { user.recent }.to raise_error(ArgumentError)
    end

    it "passes the current relation, arguments and block to callable objects" do
      filter = Object.new
      def filter.call(relation, id, active:)
        yield relation.where(company_id: id, active:)
      end
      user.scope :filtered, filter

      expect(user.filtered(1, active: true) { |rel| rel.order(:id) }.to_a.map(&:id)).to eq([42, 43])
      expect(user.where(id: 43).filtered(1, active: true) { |rel| rel.limit(1) }.to_a.map(&:id)).to eq([43])
    end

    it "keeps the exact receiver when a conditional scope returns nil" do
      user.scope :maybe_company, ->(id) { where(company_id: id) if id }
      base = user.where(active: true).order(:id)

      expect(base.maybe_company(nil)).to equal(base)
      expect(user.maybe_company(nil)).to eq(user.all)
      expect(base.maybe_company(1).to_a.map(&:id)).to eq([42, 43])
    end

    it "keeps scopes available when the body returns a plain relation" do
      user.scope :plain, -> { ValueRecord::Relation.new(model).where(company_id: 2) }
      user.scope :active, -> { where(active: true) }

      expect(user.plain.active.to_a.map(&:id)).to eq([45])
    end

    it "composes in either order without changing the base relation or other queries" do
      user.scope :active, -> { where(active: true) }
      user.scope "with_email", -> { where.not(email: nil) }
      user.scope :for_company, ->(id) { where(company_id: id) }

      base = user.active
      expect(base).to be_frozen
      expect(base.order(:id).to_a.map(&:id)).to eq([42, 43, 45, 46])
      expect(base.for_company(1).order(:id).to_a.map(&:id)).to eq([42, 43])
      expect(user.where(company_id: 1).active.order(:id).to_a.map(&:id)).to eq([42, 43])
      expect(base.with_email.order(:id).to_a.map(&:id)).to eq([42, 43, 46])
      expect(base.where.not(email: nil).order(:id).to_a.map(&:id)).to eq([42, 43, 46])
      expect(user.where.not(email: nil).active.order(:id).to_a.map(&:id)).to eq([42, 43, 46])
      expect(user.with_email.order(:id).to_a.map(&:id)).to eq([42, 43, 44, 46])
      expect(base.order(:id).to_a.map(&:id)).to eq([42, 43, 45, 46])
      expect(user.all.order(:id).to_a.map(&:id)).to eq([42, 43, 44, 45, 46])
    end

    it "inherits parent scopes and isolates subclass additions and overrides" do
      active = -> { where(active: true) }
      user.scope :active, active
      admin = Class.new(user) { table_name :users }
      guest = Class.new(user) { table_name :users }

      expect(admin.active.model).to equal(admin)
      expect(admin.active.order(:id).to_a.map(&:id)).to eq([42, 43, 45, 46])
      admin.scope :editors, -> { where(bio: "Editor") }
      replacement = -> { where(active: false) }
      admin.scope :active, replacement
      user.scope :by_id, -> { order(:id) }

      expect(admin.scopes).to include(active: replacement, by_id: user.scopes.fetch(:by_id))
      expect(admin.scopes).to be_frozen
      expect(admin.by_id.active.to_a.map(&:id)).to eq([44])
      expect(admin.editors.first).to be_a(admin)
      [user, guest].each do |model|
        expect(model.scopes).to include(active: active)
        expect(model.scopes).not_to have_key(:editors)
        expect(model).not_to respond_to(:editors)
        expect(model.all).not_to respond_to(:editors)
        expect(model.active.by_id.to_a.map(&:id)).to eq([42, 43, 45, 46])
      end
    end

    it "isolates overlapping scope evaluations and leaves all unfiltered in each thread" do
      ready = Queue.new
      resume = Queue.new
      user.scope :for_company, ->(id) {
        filtered = where(company_id: id)
        ready << id
        resume.pop
        filtered
      }

      threads = [1, 2].map do |id|
        Thread.new { [user.for_company(id), user.all] }
      end
      begin
        expect(2.times.map { ready.pop(timeout: 5) }).to contain_exactly(1, 2)
        expect(user.all.where_clause).to be_empty
      ensure
        resume.close
        threads.each(&:join)
      end

      # Execute on the thread that owns the PostgreSQL connection.
      results = threads.map do |thread|
        filtered, unfiltered = thread.value
        expect(unfiltered.where_clause).to be_empty
        filtered.order(:id).to_a.map(&:id)
      end
      expect(results).to eq([[42, 43], [44, 45]])
    end

    it "honors changes to filters and ordering without merging the original clauses back in" do
      user.scope :switch_company, ->(id) { rewhere(company_id: id) }
      user.scope :unordered, -> { except(:order) }
      user.scope :active, -> { where(active: true) }

      base = user.where(company_id: 1).order(:id)
      expect(base.switch_company(2).order_values).to eq(base.order_values)
      expect(base.switch_company(2).unordered.active.to_a.map(&:id)).to eq([45])
      expect(base.unordered.order_values).to be_empty
    end
  end

  it "rejects values other than nil or a relation for the same model and table" do
    post = Class.new(user) { table_name :posts }
    other_table = ValueRecord::Relation.new(user, table: post.arel_table)
    user.scope :invalid, ->(value) { value }

    [[], 42, "sql", false, post.all, Class.new(user) { table_name :users }.all, other_table].each do |value|
      expect { user.invalid(value) }.to raise_error(TypeError, /invalid.*same model and table/)
    end
  end

  it "publishes frozen scope registries, keyed by symbol, without mutating earlier snapshots" do
    active = -> { where(active: true) }
    expect(user.scopes).to eq({}).and be_frozen
    user.scope "active", active
    snapshot = user.scopes
    user.scope :recent, ->(n) { order(id: :desc).limit(n) }

    expect(snapshot).to eq(active: active).and be_frozen
    expect(user.scopes.keys).to eq([:active, :recent])
  end

  it "rejects invalid names and missing or non-callable bodies before registration" do
    [nil, 42, [], "", "1active", "bad name", "active=", "bad\nname"].each do |name|
      expect { user.scope(name, -> { all }) }.to raise_error(ArgumentError, /scope name/)
    end
    expect { user.scope(:active) }.to raise_error(ArgumentError)
    [nil, "where", user.all].each do |body|
      expect { user.scope(:active, body) }.to raise_error(ArgumentError, /call/)
    end
    expect(user.scopes).to be_empty
    expect(user).not_to respond_to(:active)
    expect(user.all).not_to respond_to(:active)
  end

  it "rejects duplicate declarations on the same class without replacing either method" do
    original = -> { where(active: true) }
    user.scope :active, original

    expect { user.scope("active", -> { none }) }.to raise_error(ArgumentError, /active.*already/)
    expect(user.scopes.fetch(:active)).to equal(original)
    expect(user.active).to eq(user.where(active: true))
    expect(user.all.active).to eq(user.active)
  end

  it "protects model and relation methods of all visibilities, including persistence names" do
    class << user
      protected

      def internal_report
      end
    end
    names = %i[
      where order limit all none find find_by first to_a each or and merge rewhere unscope except
      to_sql inspect model table state with_state scope scopes relation_class table_name adapter
      new fields primary_key insert_all upsert_all internal_report normalize_field_names superclass
      create! update! delete!
    ]
    names.each do |name|
      expect { user.scope(name, -> { all }) }.to raise_error(ArgumentError, /#{name}/)
    end
    expect(user.scopes).to be_empty
    expect(user.all).not_to respond_to(:table_name)
    expect(user).not_to respond_to(:with_state)
  end

  it "loads with no database driver or ORM dependencies", :isolation do
    script = <<~'RUBY'
      require "value_record/scoping"
      abort "Missing mixin" unless defined?(ValueRecord::Scoping)
      forbidden = %w[pg rails railties activerecord activemodel activesupport sequel]
      loaded = Gem.loaded_specs.keys & forbidden
      abort "Unexpected gems: #{loaded.inspect}" unless loaded.empty?
      features = $LOADED_FEATURES.grep(%r{/(?:pg|rails|active_record|active_model|active_support|sequel)(?:/|\.rb$)})
      abort "Unexpected features: #{features.inspect}" unless features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "keeps scopes off records and provides no implicit scoping API" do
    user.fields :id
    user.scope :active, -> { where(active: true) }

    expect(user.new(id: 1)).not_to respond_to(:active)
    %i[default_scope current_scope unscoped scoping].each do |name|
      expect(user).not_to respond_to(name)
      expect(user.all).not_to respond_to(name)
    end
  end

  it "preserves the relation inspection format for anonymous relation subclasses" do
    user.scope :active, -> { where(active: true) }
    expect(user.active.inspect).to eq(ValueRecord::Relation.new(user).where(active: true).inspect)
  end

  it "does not overwrite a subclass method that shadows an inherited scope" do
    user.scope :active, -> { where(active: true) }
    child = Class.new(user) do
      def self.active
        :custom
      end
    end

    expect { child.scope(:active, -> { none }) }.to raise_error(ArgumentError, /active/)
    expect(child.active).to eq(:custom)
  end

  it "permits a scope named open, which Ruby defines privately on every object" do
    parent = Class.new(ValueRecord::Record) do
      self.table_name = "users"
      scope :open, -> { where(active: true) }
    end
    child = Class.new(parent) do
      self.table_name = "users"
      scope :open, -> { where(active: false) }
    end

    expect(parent.open).to be_a(ValueRecord::Relation)
    expect(parent.limit(1).open.to_sql).to include(%("active" = ))
    expect(child.open).not_to eq(parent.open)
    expect { parent.scope(:open, -> { all }) }.to raise_error(ArgumentError, /already declared/)

    own_method = Class.new(ValueRecord::Record) do
      self.table_name = "users"
      def self.open = :mine
    end
    expect { own_method.scope(:open, -> { all }) }.to raise_error(ArgumentError, /conflicts/)
    expect { own_method.scope(:raise, -> { all }) }.to raise_error(ArgumentError, /conflicts/)
  end
end
