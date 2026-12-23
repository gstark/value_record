# frozen_string_literal: true

require File.expand_path("lib/value_record/version", __dir__)

Gem::Specification.new do |spec|
  spec.name = "value_record"
  spec.version = ValueRecord::VERSION
  spec.authors = ["Gavin Stark"]
  spec.summary = "Immutable Ruby values for PostgreSQL queries"
  spec.homepage = "https://github.com/gstark/value_record"
  spec.metadata["source_code_uri"] = spec.homepage
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3.0"
  spec.files = (Dir.glob("lib/**/*.rb") + ["README.md", "LICENSE.txt", "THIRD_PARTY_NOTICES.md"]).sort
  spec.require_paths = ["lib"]

  spec.add_dependency "bigdecimal", ">= 3.1", "< 5.0"
  spec.add_dependency "pg", ">= 1.5", "< 2.0"
end
