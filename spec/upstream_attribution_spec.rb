# frozen_string_literal: true

require "rubygems/package"
require "spec_helper"
require "tempfile"

RSpec.describe "Upstream attribution" do
  it "retains Rails and Arel MIT copyright notices and pinned commit in THIRD_PARTY_NOTICES.md" do
    notices_path = File.expand_path("../THIRD_PARTY_NOTICES.md", __dir__)
    expect(File.exist?(notices_path)).to be(true)

    content = File.read(notices_path)
    expect(content).to include("https://github.com/rails/rails")
    expect(content).to include("v8.1.4.1")
    expect(content).to include("3f290b759c8e2ffe7c257951b1255740751355e4")
    expect(content).to include("Copyright (c) David Heinemeier Hansson")
    expect(content).to include("Arel originally copyright (c) 2007-2016 Nick Kallen, Bryan Helmkamp, Emilio Tagua, Aaron Patterson")
    expect(content).to include("Permission is hereby granted, free of charge, to any person obtaining")
    expect(content).to include('THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND')
  end

  it "ships THIRD_PARTY_NOTICES.md and LICENSE.txt in the built gem while excluding docs, specs, and gemfiles" do
    Tempfile.create(["value_record-notices-", ".gem"], ".") do |file|
      spec = Gem::Specification.load("value_record.gemspec")
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, false, false, file.path)
      end

      contents = Gem::Package.new(file.path).contents
      expect(contents).to include("THIRD_PARTY_NOTICES.md", "LICENSE.txt", "README.md")
      expect(contents).not_to include("doc/upstream_sources.md")
      expect(contents.none? { |path| path.start_with?("doc/", "spec/", "gemfiles/") }).to be(true)
    end
  end

  it "pins Rails v8.1.4.1 SHAs and maps all upstream categories in doc/upstream_sources.md" do
    doc_path = File.expand_path("../doc/upstream_sources.md", __dir__)
    expect(File.exist?(doc_path)).to be(true)

    content = File.read(doc_path)
    expect(content).to include("https://github.com/rails/rails")
    expect(content).to include("v8.1.4.1")
    expect(content).to include("40179933e3c89626291a29b6e1a7f9b726d55e19")
    expect(content).to include("3f290b759c8e2ffe7c257951b1255740751355e4")

    expected_paths = [
      "activerecord/lib/arel/table.rb",
      "activerecord/lib/arel/select_manager.rb",
      "activerecord/lib/arel/nodes.rb",
      "activerecord/lib/arel/nodes/homogeneous_in.rb",
      "activerecord/lib/arel/visitors/visitor.rb",
      "activerecord/lib/arel/visitors/to_sql.rb",
      "activerecord/lib/arel/visitors/postgresql.rb",
      "activerecord/lib/arel/collectors/sql_string.rb",
      "activerecord/lib/arel/collectors/bind.rb",
      "activerecord/lib/active_record/relation/where_clause.rb",
      "activerecord/lib/active_record/relation/predicate_builder.rb",
      "activerecord/lib/active_record/relation/predicate_builder/array_handler.rb",
      "activerecord/test/cases/arel/visitors/postgres_test.rb",
      "activerecord/test/cases/relation/where_clause_test.rb",
      "activerecord/test/cases/relation/predicate_builder_test.rb"
    ]
    expected_paths.each do |path|
      expect(content).to include(path)
    end
  end

  it "defines the adapted-file header template, local boundaries, and traceable URLs in doc/upstream_sources.md" do
    doc_path = File.expand_path("../doc/upstream_sources.md", __dir__)
    expect(File.exist?(doc_path)).to be(true)

    content = File.read(doc_path)
    expect(content).to include("# frozen_string_literal: true")
    expect(content).to include("# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)")
    expect(content).to include("# Source: activerecord/lib/<exact/path.rb>")
    expect(content).to include("# License: MIT (see THIRD_PARTY_NOTICES.md)")
    expect(content).to include("# Local changes:")

    expect(content).to include("lib/value_record/arel/")
    expect(content).to include("lib/value_record/relation/")
    expect(content).to include("ValueRecord::Arel")
    expect(content).to include("ValueRecord::Relation")
    expect(content).to include("Arel::Table.engine")
    expect(content).to include("ValueRecord::Arel::Nodes::*")
    expect(content).to include("$1, $2")

    expect(content).to include("lib/value_record/arel/visitors/postgresql.rb")
    expect(content).to include("https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/lib/arel/visitors/postgresql.rb")
    expect(content).to include("https://github.com/rails/rails/blob/3f290b759c8e2ffe7c257951b1255740751355e4/activerecord/test/cases/arel/visitors/postgres_test.rb")
  end

  it "maps every Rails-attributed file under lib/value_record/ with its MIT header in doc/upstream_sources.md" do
    root = File.expand_path("..", __dir__)
    doc = File.read(File.join(root, "doc/upstream_sources.md"))
    allowed_areas = %w[arel-ast dml-write-nodes pg-visitor-binds bound-sql where-clause predicate-builder]

    adapted_files = Dir.glob(File.join(root, "lib/**/*.rb")).sort.filter_map do |full_path|
      content = File.read(full_path)
      next unless content.include?("Adapted from Ruby on Rails") || content.include?("Source: activerecord/")

      full_path.delete_prefix("#{root}/")
    end

    expect(adapted_files).not_to be_empty

    mapped_rows = doc.scan(%r{^\|\s*`(lib/value_record/[^`]+\.rb)`\s*\|\s*`(activerecord/lib/[^`]+\.rb)`\s*\|\s*`([^`]+)`\s*\|})
    expect(mapped_rows.map(&:first).uniq.size).to eq(mapped_rows.size)

    mapped_by_local = mapped_rows.to_h { |local_path, upstream_path, area| [local_path, [upstream_path, area]] }
    expect(mapped_by_local.keys.sort).to eq(adapted_files)

    adapted_files.each do |relative_path|
      lines = File.readlines(File.join(root, relative_path), chomp: true).first(6)
      upstream_path, area = mapped_by_local.fetch(relative_path)

      expect(lines[0]).to eq("# frozen_string_literal: true"), relative_path
      expect(lines[2]).to eq("# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)"), relative_path
      expect(lines[3]).to eq("# Source: #{upstream_path}"), relative_path
      expect(lines[4]).to eq("# License: MIT (see THIRD_PARTY_NOTICES.md)"), relative_path
      expect(lines[5]).to match(/\A# Local changes: .+/), relative_path
      expect(allowed_areas).to include(area), "#{relative_path} mapped to unknown area #{area.inspect}"
    end
  end

  it "keeps runtime dependencies restricted to bigdecimal and pg in value_record.gemspec" do
    spec = Gem::Specification.load(File.expand_path("../value_record.gemspec", __dir__))

    expect(spec.runtime_dependencies.map(&:name).sort).to eq(%w[bigdecimal pg])
    expect(spec.files).to include("THIRD_PARTY_NOTICES.md", "LICENSE.txt")
  end
end
