# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "support/fixtures"
require "value_record"

RSpec.describe "README library additions" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  before(:context) { TestSupport::TestDatabase.setup! }
  before do
    connection.exec("BEGIN")
    TestSupport::Fixtures.seed!(connection)
    stub_const("User", Class.new(ValueRecord::Record))
    stub_const("Company", Class.new(ValueRecord::Record))
    User.adapter = adapter
    Company.adapter = adapter
    User.belongs_to :company
  end
  after do
    adapter.close
    connection.exec("ROLLBACK")
    connection.close
  end

  ["PostgreSQL time of day", "Row locks", "After-commit blocks", "Qualified columns and ordering expressions", "Implicit finder order"].each do |heading|
    it "executes the #{heading} example" do
      readme = File.read(File.expand_path("../README.md", __dir__))
      section = readme.split("### #{heading}\n", 2).last
      expect(readme).to include("### #{heading}\n")
      code = section.split(/^###? /, 2).first[/```ruby\n(.*?)```/m, 1]
      expect(code).not_to be_nil
      # The README uses the configured adapter and model constants from setup.
      eval(code, binding, "README.md") # standard:disable Security/Eval -- Execute only examples from the repository README.
    end
  end
end
