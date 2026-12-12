# frozen_string_literal: true

module ReferenceComparison
  module NamedQueries
    def self.run(name, runner, candidate: false)
      case name
      when "find_user_42" then runner.find_user(42)
      when "missing_user" then runner.find_user(999_999)
      when "active_users_with_email" then runner.active_users(require_email: true)
      when "mismatched_predicate_probe" then runner.active_users(require_email: !candidate)
      else raise ArgumentError, "Unknown comparison query"
      end
    end
  end
end
