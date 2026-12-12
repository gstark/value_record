# frozen_string_literal: true

require "bundler"
require "fileutils"
require "open3"
require "rbconfig"
require "rubygems/package"
require "spec_helper"
require "support/test_database"
require "tmpdir"
require "value_record"

RSpec.describe "Built ValueRecord gem" do
  before(:context) do
    @root = File.expand_path("..", __dir__)
    @directory = Dir.mktmpdir("value_record_package")
    path = File.join(@directory, "value_record.gem")
    @output, status = Bundler.with_unbundled_env do
      Open3.capture2e(RbConfig.ruby, "-S", "gem", "build", "value_record.gemspec", "--output", path, chdir: @root)
    end
    raise @output unless status.success?

    @package = Gem::Package.new(path)
    @package.extract_files(@directory)
  end

  after(:context) do
    FileUtils.remove_entry(@directory) if @directory
  end

  it "builds without RubyGems warnings on either output stream" do
    expect(@output).not_to match(/warning/i)
  end

  it "ships exactly the library, README, license and third-party notices" do
    expected = Dir.glob("lib/**/*.rb", base: @root) + %w[README.md LICENSE.txt THIRD_PARTY_NOTICES.md]
    expect(@package.contents).to match_array(expected)

    excluded = %w[spec reference gemfiles benchmarks doc .github .git* Gemfile* Rakefile .env* *.pem *.key *secret* *.gem]
    components = @package.contents.flat_map { |path| path.split("/") }
    excluded.each do |pattern|
      expect(components.select { |name| File.fnmatch?(pattern, name, File::FNM_CASEFOLD) }).to be_empty
    end
  end

  it "contains no hardcoded database credentials or task identifiers" do
    credentials = %r{
      postgres(?:ql)?://[^\s/]+:[^\s/]+@ |
      (?:password|pguser|username|user)["']?\s*(?:=>|:|=)\s*["'][^"']+["'] |
      \b(?:PGPASSWORD|PGUSER|POSTGRES_PASSWORD|POSTGRES_USER|password)\s*=\s*[\w.-]+
    }ix
    task_id = /\bslip(?:\s+(?:task|id))?[\s`#:_-]*\d+(?:\.\d+)*\b/i
    @package.contents.each do |path|
      content = File.read(File.join(@directory, path))
      expect(content).not_to match(credentials), "Database credentials in #{path}"
      expect(content).not_to match(task_id), "Task identifier in #{path}"
    end
  end

  it "ships both MIT licenses and the pinned Rails attribution" do
    expect(@package.spec.licenses).to eq(["MIT"])
    license = File.read(File.join(@directory, "LICENSE.txt"))
    notices = File.read(File.join(@directory, "THIRD_PARTY_NOTICES.md"))
    expect(license).to include("MIT License", "ValueRecord contributors")
    expect(notices).to include("Ruby on Rails", "v8.1.4.1", "3f290b759c8e2ffe7c257951b1255740751355e4",
      "License: MIT", "Copyright (c) David Heinemeier Hansson", "Arel originally copyright")
    [license, notices].each do |text|
      expect(text).to include("Permission is hereby granted, free of charge", 'THE SOFTWARE IS PROVIDED "AS IS"')
    end
  end

  def runtime_specs(spec, resolved = {})
    spec.runtime_dependencies.each do |dependency|
      next if resolved.key?(dependency.name)

      installed = Gem::Specification.find_by_name(dependency.name, dependency.requirement)
      resolved[dependency.name] = installed
      runtime_specs(installed, resolved)
    end
    resolved
  end

  it "bounds both runtime dependencies and keeps the complete dependency tree free of Rails and Sequel" do
    dependencies = @package.spec.runtime_dependencies
    expect(dependencies.map(&:name)).to contain_exactly("bigdecimal", "pg")
    expect(dependencies.to_h { |dep| [dep.name, dep.requirement] }).to eq(
      "bigdecimal" => Gem::Requirement.new(">= 3.1", "< 5.0"),
      "pg" => Gem::Requirement.new(">= 1.5", "< 2.0")
    )

    names = runtime_specs(@package.spec).keys
    expect(names & %w[rails activerecord activemodel activesupport arel sequel]).to be_empty
    expect(names).to contain_exactly("bigdecimal", "pg")
  end

  it "adds only seven public instance methods to the equivalent Data interface" do
    fields = %i[id company_id first_name last_name email bio active lock_version created_at updated_at]
    record_class = Class.new(ValueRecord::Record)
    record_class.fields(*fields)
    record = record_class.new
    data = ::Data.define(*fields).new(**record.to_h)

    expect((record.public_methods - data.public_methods).sort).to eq(%i[
      association association_loaded? changed? changes loaded_associations new_record? persisted?
    ])
    expect(data.public_methods - record.public_methods).to be_empty

    forbidden = %i[
      create create! save save! update update! delete delete! destroy destroy! reload transaction
      before_save after_save before_create after_create valid? invalid? validate errors
      all where order limit find find_by first first! joins includes pluck count exists?
    ]
    expect(forbidden.select { |name| record.respond_to?(name) }).to be_empty
  end

  it "runs the unpacked gem against PostgreSQL without the project bundle", :isolation do
    TestSupport::TestDatabase.ensure_database!
    paths = [File.join(@directory, "lib")]
    paths.concat(runtime_specs(@package.spec).values.flat_map(&:full_require_paths))
    env = {"RUBYOPT" => "", "RUBYLIB" => nil, "GEM_HOME" => @directory, "GEM_PATH" => @directory}
    output, status = Bundler.with_unbundled_env do
      Open3.capture2e(env, RbConfig.ruby, "-I", paths.join(File::PATH_SEPARATOR), "-e", live_example, chdir: @directory)
    end
    expect(status).to be_success, output
    expect(output).to eq("OK\n")
  end

  def live_example
    <<~'RUBY'
      # frozen_string_literal: true

      require "value_record"

      def check_isolation
        forbidden = %w[rails railties activerecord activemodel activesupport active_record active_model active_support arel sequel bundler rspec]
        gems = Gem.loaded_specs.select do |name, spec|
          forbidden.include?(name) || (!spec.default_gem? && !%w[bigdecimal pg].include?(name))
        end.keys
        features = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden)})(?:/|\.rb$|-)})
        features.reject! { |path| path.start_with?(File.expand_path("lib/value_record/arel")) }
        raise "Unexpected gems: #{gems}" unless gems.empty?
        raise "Unexpected features: #{features}" unless features.empty?
      end

      check_isolation
      raise "Wrong library" unless $LOADED_FEATURES.include?(File.expand_path("lib/value_record.rb"))
      raise "Eager pg load" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }

      class Company < ValueRecord::Record
        table_name :companies
      end

      class User < ValueRecord::Record
        belongs_to :company
      end

      database = if ENV["VALUE_RECORD_TEST_DATABASE_URL"]
        {url: ENV.fetch("VALUE_RECORD_TEST_DATABASE_URL")}
      else
        {dbname: ENV.fetch("VALUE_RECORD_TEST_DB", "value_record_test")}
      end
      adapter = ValueRecord::Adapter.from_config(ValueRecord::Config.new(**database, pool_size: 1))
      begin
        adapter.execute("CREATE TEMP TABLE companies (id serial PRIMARY KEY, name text NOT NULL)")
        adapter.execute(<<~SQL)
          CREATE TEMP TABLE users (
            id serial PRIMARY KEY, company_id integer REFERENCES companies,
            first_name text NOT NULL, email text, bio text
          )
        SQL
        adapter.execute("SET search_path TO pg_temp")
        Company.adapter = User.adapter = adapter
        company = Company.create!(name: "North Press")
        created = User.create!(company_id: company.id, first_name: "Ada", email: "ada@example.com")
        found = User.find(created.id)
        raise "Invalid snapshot" unless found == created && found.persisted? && !found.changed?

        edited = found.with(first_name: "Augusta").with(bio: "Writer")
        capture = adapter.capture_queries { User.update!(edited) }
        sql = capture.application_events.fetch(0).sql
        columns = sql.partition(" WHERE ").first.scan(/"(\w+)" = /).flatten
        raise "Expected partial update: #{sql}" unless columns.sort == %w[bio first_name]
        saved = capture.result
        raise "Lost edits" unless saved.first_name == "Augusta" && saved.bio == "Writer" && User.find(saved.id) == saved

        reverted = saved.with(bio: "Draft").with(bio: saved.bio)
        queries = adapter.count_queries(include_schema: true, include_transactions: true) { User.update!(reverted) }
        raise "Reverted edit issued SQL" unless queries.zero?

        row = User.select(:id, :email).where(id: saved.id).first!
        raise "Invalid projection" unless row.instance_of?(ValueRecord::Projection) && row.email == saved.email && !row.key?(:bio)
        User.create!(first_name: "Sam")
        raise "Invalid join" unless User.joins(:company).pluck(:id) == [saved.id]
        raise "Invalid count" unless User.count == 2
        begin
          saved.association(:company)
          raise "Read an unloaded association"
        rescue ValueRecord::Associations::AssociationNotLoadedError
        end
        loaded = User.includes(:company).find(saved.id)
        raise "Missing company" unless loaded.association(:company) == company

        adapter.transaction do
          User.delete!(saved.id)
          raise "Delete failed in transaction" if User.exists?(saved.id)
          raise ValueRecord::Rollback
        end
        raise "Rollback failed" unless User.find(saved.id) == saved
        deleted = User.delete!(saved.id)
        raise "Delete failed" if deleted.persisted? || User.exists?(saved.id)
      ensure
        adapter.close
      end
      check_isolation
      puts "OK"
    RUBY
  end
end
