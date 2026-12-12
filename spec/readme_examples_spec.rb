# frozen_string_literal: true

require "open3"
require "rbconfig"
require "rubygems/package"
require "spec_helper"
require "tempfile"
require "tmpdir"

RSpec.describe "README documentation and examples" do
  def repo_root
    File.expand_path("..", __dir__)
  end

  def readme_path
    File.join(repo_root, "README.md")
  end

  def readme_content
    File.read(readme_path)
  end

  def extract_ruby_blocks(markdown)
    blocks = []
    lines = markdown.lines
    in_block = false
    start_line = nil
    buffer = []

    lines.each_with_index do |line, index|
      if !in_block && line.match?(/\A```ruby\s*\z/)
        in_block = true
        start_line = index + 2
        buffer = []
      elsif in_block && line.match?(/\A```\s*\z/)
        blocks << {start_line: start_line, code: buffer.join}
        in_block = false
      elsif in_block
        buffer << line
      end
    end

    raise "Unclosed ```ruby code fence in README.md" if in_block

    blocks
  end

  describe "README Ruby code blocks" do
    it "parses every ruby fenced block with ruby -wc with zero errors and zero warnings" do
      blocks = extract_ruby_blocks(readme_content)
      expect(blocks.size).to be >= 8

      blocks.each_with_index do |block, index|
        Tempfile.create(["readme_block_#{index}_", ".rb"]) do |file|
          file.write("# frozen_string_literal: true\n")
          file.write(block[:code])
          file.flush

          _, stderr, status = Open3.capture3(RbConfig.ruby, "-wc", file.path)
          expect(status).to be_success,
            "Syntax error in README.md ruby block ##{index + 1} (starting line #{block[:start_line]}):\n#{stderr}\n#{block[:code]}"
          expect(stderr).to be_empty,
            "Ruby warning in README.md ruby block ##{index + 1} (starting line #{block[:start_line]}):\n#{stderr}\n#{block[:code]}"
        end
      end
    end
  end

  describe "README sections and accuracy" do
    it "documents all supported API areas without stale design-only disclaimers" do
      content = readme_content

      expect(content).not_to include("Design only")
      expect(content).not_to include("no installable gem yet")

      required_topics = [
        /##\s+Installation/i,
        /##\s+Setup/i,
        /##\s+Reading/i,
        /##\s+Projections/i,
        /##\s+Joins/i,
        /##\s+Immutable changes/i,
        /##\s+Transactions/i,
        /##\s+Query instrumentation/i,
        /##\s+Intentional differences/i,
        /##\s+Upstream attribution/i
      ]
      required_topics.each do |heading_pattern|
        expect(content).to match(heading_pattern), "Expected README.md to include heading matching #{heading_pattern.inspect}"
      end

      required_api_terms = [
        "Adapter.from_config",
        "Adapter.from_connection",
        "ValueRecord::Record",
        "optimistic_locking true",
        "belongs_to",
        "has_one",
        "has_many",
        "ValueRecord::SqlExpression",
        "ValueRecord::Projection",
        "reselect",
        "pluck",
        "pick",
        "ids",
        "find_each",
        "find_in_batches",
        "left_joins",
        "where.missing",
        "where.associated",
        "preload",
        "includes",
        "association_loaded?",
        "ValueRecord::Associations::AssociationNotLoadedError",
        "ValueRecord::StaleRecordError",
        "allow_unfiltered: true",
        "insert_all!",
        "upsert_all",
        "requires_new: true",
        "ValueRecord::Rollback",
        "capture_queries",
        "count_queries",
        "v8.1.4.1"
      ]
      required_api_terms.each do |term|
        expect(content).to include(term), "Expected README.md to document #{term.inspect}"
      end
    end

    it "links only to existing local repository files and references key documentation" do
      content = readme_content

      expected_doc_links = [
        "THIRD_PARTY_NOTICES.md",
        "LICENSE.txt",
        "doc/compatibility_audit.md",
        "doc/associations_loading.md",
        "doc/transactions_and_snapshots.md",
        "doc/benchmarks.md",
        "doc/upstream_sources.md",
        "doc/upstream_update_playbook.md",
        "doc/examples/readme_walkthrough.rb",
        "doc/examples/lifecycle.rb",
        "doc/examples/offline_preloaded_graph.rb"
      ]
      expected_doc_links.each do |relative_path|
        expect(content).to include(relative_path), "Expected README.md to reference #{relative_path}"
        expect(File.exist?(File.join(repo_root, relative_path))).to be(true), "Referenced file missing: #{relative_path}"
      end

      relative_links = content.scan(/\[[^\]]+\]\(([^)#]+)(?:#[^)]+)?\)/).flatten.reject do |target|
        target.start_with?("http://", "https://", "mailto:")
      end
      expect(relative_links).not_to be_empty

      relative_links.each do |target|
        full_path = File.expand_path(target, repo_root)
        expect(File.exist?(full_path)).to be(true), "Broken relative link in README.md: #{target}"
      end
    end
  end

  describe "runnable README walkthrough example" do
    it "executes doc/examples/readme_walkthrough.rb cleanly against PostgreSQL" do
      script_path = File.join(repo_root, "doc", "examples", "readme_walkthrough.rb")
      expect(File.exist?(script_path)).to be(true)

      env = {}
      env["VALUE_RECORD_TEST_DB"] = ENV["VALUE_RECORD_TEST_DB"] if ENV["VALUE_RECORD_TEST_DB"]
      env["VALUE_RECORD_TEST_DATABASE_URL"] = ENV["VALUE_RECORD_TEST_DATABASE_URL"] if ENV["VALUE_RECORD_TEST_DATABASE_URL"]

      stdout, stderr, status = Open3.capture3(
        env,
        RbConfig.ruby,
        "-I#{File.join(repo_root, "lib")}",
        "-I#{File.join(repo_root, "spec")}",
        script_path
      )

      expect(status).to be_success, "stdout:\n#{stdout}\nstderr:\n#{stderr}"
      expect(stderr).to be_empty
      expect(stdout).to include("Clean snapshot (create! / find)")
      expect(stdout).to include("Chained with + partial update!")
      expect(stdout).to include("Reverted edit update! (0 SQL)")
      expect(stdout).to include("Partial select -> Projection")
      expect(stdout).to include("Explicit includes(:company, :posts)")
      expect(stdout).to include("Unloaded association -> AssociationNotLoadedError (0 SQL)")
      expect(stdout).to include("Joins, where.missing, pluck, count")
      expect(stdout).to include("Optimistic locking -> StaleRecordError")
      expect(stdout).to include("Transaction rollback + savepoint recovery")
      expect(stdout).to include("Filtered update_all + delete!")
      expect(stdout).to include("README walkthrough verified: OK")
    end
  end

  describe "local gem build and installation guidance" do
    it "matches value_record.gemspec metadata and builds a clean gem package into a temp directory" do
      gemspec_path = File.join(repo_root, "value_record.gemspec")
      spec = Dir.chdir(repo_root) { Gem::Specification.load(gemspec_path) }
      content = readme_content

      expected_gem_file = "#{spec.name}-#{spec.version}.gem"
      expect(content).to include("gem \"#{spec.name}\"")
      expect(content).to include("gem build value_record.gemspec")
      expect(content).to include("gem install ./#{expected_gem_file}")
      expect(content).to include(spec.required_ruby_version.to_s)
      expect(spec.runtime_dependencies.map(&:name).sort).to eq(%w[bigdecimal pg])

      Dir.mktmpdir("value_record_gem_build_") do |tmpdir|
        gem_path = File.join(tmpdir, expected_gem_file)

        Dir.chdir(repo_root) do
          Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
            Gem::Package.build(spec, false, false, gem_path)
          end
        end

        expect(File.exist?(gem_path)).to be(true)

        contents = Gem::Package.new(gem_path).contents
        lib_files = Dir.chdir(repo_root) { Dir.glob("lib/**/*.rb").sort }

        expect(contents).to include("README.md", "LICENSE.txt", "THIRD_PARTY_NOTICES.md")
        expect(contents).to include(*lib_files)
        expect(contents.none? { |path| path.start_with?("spec/", "reference/", "gemfiles/", "benchmarks/", "doc/") }).to be(true)
      end
    end
  end
end
