# frozen_string_literal: true

require "bundler"
require "open3"
require "rubygems/package"
require "spec_helper"
require "tempfile"
require "value_record"

RSpec.describe ValueRecord do
  it "exposes a frozen three-part version" do
    expect(ValueRecord::VERSION).to match(/\A\d+\.\d+\.\d+\z/).and be_frozen
  end

  it "allows missing records to be rescued as ValueRecord errors" do
    expect(ValueRecord::Error).to be < StandardError
    expect(ValueRecord::RecordNotFound).to be < ValueRecord::Error
  end

  describe "isolation", :isolation do
    def check_in_fresh_ruby(script)
      Bundler.with_unbundled_env do
        _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-rvalue_record", "-e", script)
        expect(status).to be_success, stderr
      end
    end

    it "loads without the PostgreSQL driver or a connection" do
      check_in_fresh_ruby <<~RUBY
        if defined?(PG::Connection) && ObjectSpace.each_object(PG::Connection).any?
          abort "Found a PostgreSQL connection"
        end
        abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }
      RUBY
    end

    it "loads without Rails or Sequel features" do
      check_in_fresh_ruby <<~'RUBY'
        forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport sequel]
        leaked = $LOADED_FEATURES.select do |path|
          forbidden.any? { |name| path.include?("/#{name}") || path.end_with?("#{name}.rb") }
        end
        abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
      RUBY
    end

    it "depends only on bigdecimal and pg and keeps Rails and Sequel out of the main bundle" do
      check_in_fresh_ruby <<~'RUBY'
        require "bundler"

        dependencies = Gem::Specification.load("value_record.gemspec").runtime_dependencies.map(&:name)
        abort "Unexpected runtime dependencies: #{dependencies.inspect}" unless dependencies.sort == %w[bigdecimal pg]

        locked = Bundler::LockfileParser.new(File.read("Gemfile.lock")).specs.map(&:name)
        forbidden = locked & %w[rails activerecord activemodel activesupport sequel]
        abort "Unexpected gems: #{forbidden.inspect}" unless forbidden.empty?
      RUBY
    end
  end

  it "packages only the library, README, license, and third-party notices" do
    Tempfile.create(["value_record-", ".gem"], ".") do |file|
      spec = Gem::Specification.load("value_record.gemspec")
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, false, false, file.path)
      end
      contents = Gem::Package.new(file.path).contents
      expect(contents).to match_array(Dir.glob("lib/**/*.rb") + %w[README.md LICENSE.txt THIRD_PARTY_NOTICES.md])
    end
  end
end
