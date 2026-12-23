# frozen_string_literal: true

require "open3"
require "rbconfig"
require "spec_helper"
require "tmpdir"
require "value_record/migrations"

RSpec.describe ValueRecord::Migrations::Generator do
  def in_directory(&block)
    Dir.mktmpdir("value_record_migrations", &block)
  end

  it "writes an empty migration that is free of warnings and loads" do
    in_directory do |root|
      directory = File.join(root, "db", "migrate")
      path = described_class.generate("create_users", path: directory, now: Time.utc(2026, 1, 2, 3, 4, 5))

      expect(path).to eq(File.join(directory, "20260102030405_create_users.rb"))
      expect(File.read(path)).to eq(<<~RUBY)
        # frozen_string_literal: true

        class CreateUsers < ValueRecord::Migrations::Migration
          def up
          end

          def down
          end
        end
      RUBY
      _, stderr, status = Open3.capture3(RbConfig.ruby, "-wc", path)
      expect(status).to be_success
      expect(stderr).to be_empty

      file = ValueRecord::Migrations::MigrationFile.load_all(directory).fetch(0)
      expect(file).to have_attributes(version: "20260102030405", name: "create_users", class_name: "CreateUsers", path:)
      expect(file.load_class).to be < ValueRecord::Migrations::Migration
    end
  end

  it "uses UTC and leaves the given time unchanged" do
    in_directory do |directory|
      now = Time.new(2026, 1, 1, 1, 0, 0, "+02:00")
      expect(File.basename(described_class.generate("one", path: directory, now:))).to eq("20251231230000_one.rb")
      expect(now.utc_offset).to eq(7200)
    end
  end

  it "gives each migration a version above every existing one" do
    in_directory do |directory|
      now = Time.utc(2026, 1, 2, 3, 4, 5)
      paths = %w[one two three].map { |name| described_class.generate(name, path: directory, now:) }
      expect(paths.map { |path| File.basename(path) }).to eq(%w[
        20260102030405_one.rb 20260102030406_two.rb 20260102030407_three.rb
      ])
    end
  end

  it "normalizes CamelCase, acronyms, spaces and hyphens" do
    in_directory do |directory|
      {
        "CreateUsers" => ["create_users", "CreateUsers"],
        "AddHTTPServer" => ["add_http_server", "AddHttpServer"],
        "add email-to users" => ["add_email_to_users", "AddEmailToUsers"],
        :add_index2 => ["add_index2", "AddIndex2"],
        "__drop__posts_" => ["drop_posts", "DropPosts"]
      }.each do |given, (snake_name, class_name)|
        path = described_class.generate(given, path: directory)
        expect(File.basename(path)).to match(/\A\d{14}_#{snake_name}\.rb\z/)
        expect(File.read(path)).to include("class #{class_name} < ")
      end
    end
  end

  it "rejects invalid names without writing a file" do
    in_directory do |directory|
      ["", "  ", "_", nil, 12, "2fa", "drop;table", "../escape", "café", "two\nlines"].each do |name|
        expect { described_class.generate(name, path: directory) }.to raise_error(ArgumentError), name.inspect
      end
      expect(Dir.children(directory)).to be_empty
    end
  end

  it "refuses a class name that another migration in the directory already uses" do
    in_directory do |directory|
      described_class.generate("create_users", path: directory)
      expect { described_class.generate("CreateUsers", path: directory) }
        .to raise_error(ValueRecord::Migrations::DuplicateClassNameError, /CreateUsers/)
      expect(Dir.children(directory).size).to eq(1)
    end
  end
end
