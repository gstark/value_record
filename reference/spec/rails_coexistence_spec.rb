# frozen_string_literal: true

require "bundler"
require "open3"
require "rbconfig"
require "spec_helper"

RSpec.describe "ValueRecord::Arel beside Rails Arel" do
  it "coexists with Rails activerecord 8.1.4.1 without colliding constants or compilation" do
    script = <<~'RUBY'
      require "bundler"

      # Resolve the separate reference Gemfile without creating a lockfile.
      Bundler::Definition.no_lock = true
      Bundler.ui.silence { Bundler.setup }

      require "active_record"
      require "value_record/arel"

      abort "Expected ActiveRecord 8.1.4.1" unless ActiveRecord.gem_version.to_s == "8.1.4.1"
      abort "Constants collided" if ::Arel::Table.equal?(ValueRecord::Arel::Table)
      abort "Engine leaked" if ValueRecord::Arel::Table.respond_to?(:engine)

      rails_users = ::Arel::Table.new(:users)
      rails_collector = ::Arel::Collectors::SQLString.new
      rails_quoter = Object.new
      def rails_quoter.quote_table_name(name) = %("#{name}")
      def rails_quoter.quote_column_name(name) = %("#{name}")
      def rails_quoter.quote(val) = val.is_a?(String) ? "'#{val}'" : val.to_s
      rails_visitor = ::Arel::Visitors::ToSql.new(rails_quoter)
      rails_sql = rails_visitor.accept(rails_users.project(rails_users[:id]).where(rails_users[:name].eq("alice")).ast, rails_collector).value

      vr_users = ValueRecord::Arel::Table.new(:users)
      vr_visitor = ValueRecord::Arel::Visitors::ToSql.new(ValueRecord::Arel::Quoter.new)
      vr_sql = vr_users.from.project(vr_users[:id]).where(vr_users[:name].eq("alice")).to_sql(vr_visitor)

      expected = 'SELECT "users"."id" FROM "users" WHERE "users"."name" = \'alice\''
      abort "Rails SQL mismatch: #{rails_sql}" unless rails_sql == expected
      abort "ValueRecord SQL mismatch: #{vr_sql}" unless vr_sql == expected

      begin
        vr_visitor.compile(rails_users)
        abort "Expected ValueRecord visitor to reject foreign ::Arel::Table"
      rescue ValueRecord::Arel::Visitors::UnsupportedVisitError
        # Expected isolation between ::Arel and ValueRecord::Arel visitors.
      end
    RUBY

    root = File.expand_path("../..", __dir__)
    env = {"BUNDLE_GEMFILE" => File.join(root, "gemfiles", "reference.gemfile"), "RUBYOPT" => ""}
    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3(env, RbConfig.ruby, "-I#{root}/lib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
