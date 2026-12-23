# frozen_string_literal: true

require "bundler"
require "fileutils"
require "open3"
require "rbconfig"
require "rubygems/package"
require "spec_helper"
require "tempfile"
require "tmpdir"
require "yaml"

RSpec.describe "CI checks" do
  def repo_root
    File.expand_path("..", __dir__)
  end

  def workflow_path
    File.join(repo_root, ".github", "workflows", "ci.yml")
  end

  def load_workflow
    YAML.safe_load_file(workflow_path)
  end

  it "defines a valid CI workflow triggered on push to main and pull requests with minimal permissions" do
    expect(File.exist?(workflow_path)).to be(true)

    workflow = load_workflow
    triggers = workflow.fetch("on") { workflow.fetch(true) }

    expect(workflow["name"]).to eq("CI")
    expect(triggers).to include("pull_request")
    expect(triggers.dig("push", "branches")).to include("main")
    expect(workflow["permissions"]).to eq({"contents" => "read"})
    expect(workflow.dig("concurrency", "cancel-in-progress")).to be(true)
    expect(workflow.dig("concurrency", "group")).to be_a(String).and include("github.ref")
  end

  it "runs the normal test job across Ruby 3.3 and 3.4 with PostgreSQL 17 and without reference.gemfile" do
    workflow = load_workflow
    job = workflow.dig("jobs", "test")

    expect(job).to be_a(Hash)
    expect(job["runs-on"]).to eq("ubuntu-latest")
    expect(job.dig("strategy", "fail-fast")).to be(false)
    expect(job.dig("strategy", "matrix", "ruby")).to eq(["3.3", "3.4"])

    postgres = job.dig("services", "postgres")
    expect(postgres).to be_a(Hash)
    expect(postgres["image"]).to eq("postgres:17")
    expect(postgres["ports"]).to include("5432:5432")
    expect(postgres["options"]).to include("pg_isready")
    expect(postgres["env"]).to include(
      "POSTGRES_USER" => "postgres",
      "POSTGRES_PASSWORD" => "value_record_ci",
      "POSTGRES_DB" => "postgres"
    )

    expect(job["env"]).to include(
      "PGHOST" => "127.0.0.1",
      "PGPORT" => "5432",
      "PGUSER" => "postgres",
      "PGPASSWORD" => "value_record_ci",
      "VALUE_RECORD_TEST_DB" => "value_record_test"
    )

    steps = job["steps"]
    expect(steps.any? { |step| step["uses"] == "actions/checkout@v4" }).to be(true)
    setup_ruby = steps.find { |step| step["uses"] == "ruby/setup-ruby@v1" }
    expect(setup_ruby).not_to be_nil
    expect(setup_ruby["with"]).to include(
      "ruby-version" => "${{ matrix.ruby }}",
      "bundler-cache" => true
    )

    run_commands = steps.filter_map { |step| step["run"] }
    expect(run_commands).to include("bundle exec rake syntax")
    expect(run_commands).to include("bundle exec rake lint")
    expect(run_commands).to include("bundle exec rake spec")
    expect(run_commands).to include("bundle exec rake isolation")
    expect(run_commands.any? { |cmd| cmd.include?("gem build value_record.gemspec") }).to be(true)

    serialized_job = YAML.dump(job)
    expect(serialized_job).not_to include("reference.gemfile")
    expect(serialized_job).not_to include("reference/spec")
  end

  it "runs Rails comparison specs in a separate job with PostgreSQL 17 and reference.gemfile" do
    workflow = load_workflow
    test_job = workflow.dig("jobs", "test")
    job = workflow.dig("jobs", "rails-comparison")

    expect(test_job["needs"]).to be_nil
    expect(job).to be_a(Hash)
    expect(job["runs-on"]).to eq("ubuntu-latest")
    expect(job["needs"]).to be_nil

    postgres = job.dig("services", "postgres")
    expect(postgres).to be_a(Hash)
    expect(postgres["image"]).to eq("postgres:17")
    expect(postgres["ports"]).to include("5432:5432")
    expect(postgres["options"]).to include("pg_isready")
    expect(postgres["env"]).to include(
      "POSTGRES_USER" => "postgres",
      "POSTGRES_PASSWORD" => "value_record_ci",
      "POSTGRES_DB" => "postgres"
    )

    expect(job["env"]).to include(
      "PGHOST" => "127.0.0.1",
      "PGPORT" => "5432",
      "PGUSER" => "postgres",
      "PGPASSWORD" => "value_record_ci",
      "VALUE_RECORD_TEST_DB" => "value_record_test"
    )

    steps = job["steps"]
    expect(steps.any? { |step| step["uses"] == "actions/checkout@v4" }).to be(true)
    setup_ruby = steps.find { |step| step["uses"] == "ruby/setup-ruby@v1" }
    expect(setup_ruby).not_to be_nil
    expect(setup_ruby["with"]).to include(
      "ruby-version" => "3.4",
      "bundler-cache" => true
    )

    run_commands = steps.filter_map { |step| step["run"] }
    install_index = run_commands.index("BUNDLE_GEMFILE=gemfiles/reference.gemfile bundle install")
    spec_index = run_commands.index("bundle exec rspec reference/spec")
    expect(install_index).not_to be_nil
    expect(spec_index).not_to be_nil
    expect(install_index).to be < spec_index
  end

  it "never prints or embeds database credentials in workflow run commands" do
    workflow = load_workflow
    run_commands = workflow.fetch("jobs").values.flat_map do |job|
      job.fetch("steps").filter_map { |step| step["run"] }
    end

    expect(run_commands).not_to be_empty
    run_commands.each do |command|
      expect(command).not_to match(/PGPASSWORD|POSTGRES_PASSWORD|value_record_ci/i)
      expect(command).not_to match(%r{postgres(?:ql)?://[^/\s]+:[^@\s]+@}i)
    end
  end

  it "excludes .github/workflows/ci.yml from the packaged gem" do
    spec = Gem::Specification.load(File.join(repo_root, "value_record.gemspec"))

    expect(spec.files).not_to include(".github/workflows/ci.yml")
    expect(spec.files.none? { |path| path.start_with?(".github/") }).to be(true)

    Tempfile.create(["value_record-ci-", ".gem"], repo_root) do |file|
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, false, false, file.path)
      end

      contents = Gem::Package.new(file.path).contents
      expect(contents).not_to include(".github/workflows/ci.yml")
      expect(contents.none? { |path| path.start_with?(".github/") }).to be(true)
    end
  end

  it "fails ruby -wc non-zero on a Ruby syntax error" do
    file = Tempfile.new(["broken_syntax_", ".rb"])
    begin
      file.write("# frozen_string_literal: true\n\ndef broken(\n")
      file.close

      _, stderr, status = Open3.capture3(RbConfig.ruby, "-wc", file.path)
      expect(status).not_to be_success
      expect(stderr).to include("syntax error")
    ensure
      file.close unless file.closed?
      file.unlink
    end
  end

  it "fails non-zero in a fresh Ruby process when a require is broken" do
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3(
        {"RUBYOPT" => ""},
        RbConfig.ruby,
        "-I#{File.join(repo_root, "lib")}",
        "-rvalue_record",
        "-e",
        'require "value_record/nonexistent_module"'
      )
      expect(status).not_to be_success
      expect(stderr).to include("LoadError")
    end
  end

  it "fails the isolation check non-zero when an active_record feature is loaded" do
    tmpdir = Dir.mktmpdir("value_record_isolation_check_")
    begin
      # .bundle and vendor exist when the gems are in vendor/bundle, as in CI.
      entries = %w[Gemfile Gemfile.lock Rakefile value_record.gemspec spec .bundle vendor] & Dir.children(repo_root)
      entries.each { |entry| File.symlink(File.join(repo_root, entry), File.join(tmpdir, entry)) }

      FileUtils.mkdir_p(File.join(tmpdir, "lib"))
      File.symlink(File.join(repo_root, "lib", "value_record"), File.join(tmpdir, "lib", "value_record"))
      File.write(File.join(tmpdir, "lib", "active_record.rb"), "# frozen_string_literal: true\n")
      File.write(
        File.join(tmpdir, "lib", "value_record.rb"),
        "# frozen_string_literal: true\nrequire \"active_record\"\nrequire #{File.join(repo_root, "lib", "value_record").inspect}\n"
      )

      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(
          {"BUNDLE_GEMFILE" => File.join(tmpdir, "Gemfile")},
          "bundle", "exec", "rake", "isolation",
          chdir: tmpdir
        )
      end

      expect(status).not_to be_success
      expect(stdout + stderr).to include("Unexpected features")
      expect(stdout + stderr).to include("active_record.rb")
    ensure
      FileUtils.rm_rf(tmpdir)
    end
  end

  it "succeeds running normal bundle exec rake without gemfiles/reference.gemfile" do
    tmpdir = Dir.mktmpdir("value_record_no_reference_gemfile_")
    begin
      (Dir.children(repo_root) - %w[.git gemfiles]).each do |entry|
        File.symlink(File.join(repo_root, entry), File.join(tmpdir, entry))
      end

      expect(File.exist?(File.join(tmpdir, "gemfiles", "reference.gemfile"))).to be(false)

      # Exclude this spec file in the nested rake run to avoid infinite recursion.
      stdout, stderr, status = Bundler.with_unbundled_env do
        Open3.capture3(
          {
            "BUNDLE_GEMFILE" => File.join(tmpdir, "Gemfile"),
            "SPEC_OPTS" => "--exclude-pattern spec/ci_checks_spec.rb"
          },
          "bundle", "exec", "rake",
          chdir: tmpdir
        )
      end

      expect(status).to be_success, "#{stdout}\n#{stderr}"
      expect(stdout).to include("0 failures")
    ensure
      FileUtils.rm_rf(tmpdir)
    end
  end
end
