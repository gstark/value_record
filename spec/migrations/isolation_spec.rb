# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"

RSpec.describe "ValueRecord::Migrations isolation", :isolation do
  def check_in_fresh_ruby(library, script)
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-r#{library}", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "keeps migrations, pg and rake out of the main require" do
    check_in_fresh_ruby "value_record", <<~'RUBY'
      leaked = $LOADED_FEATURES.grep(%r{/(?:value_record/migrations|pg|rake)(?:/|\.rb\z)})
      abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      abort "Defined migrations" if ValueRecord.const_defined?(:Migrations, false)
      abort "Defined PG or Rake" if defined?(PG) || defined?(Rake)
    RUBY
  end

  it "loads migrations without pg, rake, Rails or Sequel and opens no connection" do
    check_in_fresh_ruby "value_record/migrations", <<~'RUBY'
      forbidden = %w[pg rake rails active_record activerecord active_model activemodel active_support activesupport sequel]
      leaked = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden)})(?:/|\.rb\z|-\d)})
      abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      abort "Loaded a driver or framework" if defined?(PG) || defined?(Rake) || defined?(Rails) || defined?(ActiveRecord) || defined?(Sequel)
    RUBY
  end

  it "exposes the public migration classes and one error hierarchy" do
    check_in_fresh_ruby "value_record/migrations", <<~'RUBY'
      names = %i[Connection Database Generator Migration MigrationFile Migrator Schema]
      abort "Loaded tasks" if ValueRecord::Migrations.const_defined?(:Tasks, false)
      errors = %i[
        DuplicateVersionError DuplicateClassNameError IrreversibleMigrationError UnknownVersionError BaselineError
        PendingMigrationError DatabaseError SchemaDumpError SchemaLoadError
      ]
      missing = (names + errors).reject { |name| ValueRecord::Migrations.const_defined?(name, false) }
      abort "Missing: #{missing.inspect}" unless missing.empty?
      abort "Wrong base" unless ValueRecord::Migrations::Error.superclass == ValueRecord::Error
      errors.each do |name|
        abort "Wrong parent: #{name}" unless ValueRecord::Migrations.const_get(name).superclass == ValueRecord::Migrations::Error
      end
    RUBY
  end

  it "loads tasks with rake but without pg, Rails or Sequel" do
    check_in_fresh_ruby "value_record/migrations/tasks", <<~'RUBY'
      forbidden = %w[pg rails active_record activerecord active_model activemodel active_support activesupport sequel]
      leaked = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden)})(?:/|\.rb\z|-\d)})
      abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      abort "Missing tasks" unless defined?(Rake) && defined?(ValueRecord::Migrations::Tasks)
      abort "Loaded a driver or framework" if defined?(PG) || defined?(Rails) || defined?(ActiveRecord) || defined?(Sequel)
    RUBY
  end
end
