# frozen_string_literal: true

module ReferenceComparison
  module NamedQueries
    def self.run(name, candidate: false)
      case name
      when "find_user_42" then [User.find(42)]
      when "find_user_42_string" then [User.find("42")]
      when "missing_user" then [User.find(999_999)]
      when "active_company_1_users" then User.where(active: true, company_id: 1).order(id: :asc).to_a
      when "users_without_email" then User.where(email: nil).order(id: :asc).to_a
      when "active_users_with_email" then User.where(active: true).where.not(email: nil).order(id: :asc).to_a
      when "not_active_alex" then User.where.not(first_name: "Alex", active: true).order(id: :asc).to_a
      when "latest_two_active_users" then User.where(active: true).order(id: :desc).limit(2).to_a
      when "latest_active_user" then [User.where(active: true).order(id: :desc).first]
      when "first_active_user" then [User.where(active: true).first!]
      when "missing_first_bang" then [User.where(email: "missing@example.com").first!]
      when "find_by_email_hit" then [User.find_by!(email: "sam@example.com")]
      when "find_by_email_miss" then [User.find_by(email: "missing@example.com")].compact
      when "missing_find_by_bang" then [User.find_by!(email: "missing@example.com")]
      when "find_company" then [Company.find(2)]
      when "published_posts" then Post.where(published: true).order(id: :asc).to_a
      when "mismatched_predicate_probe"
        users = User.where(active: true)
        users = users.where.not(email: nil) unless candidate
        users.order(id: :asc).to_a
      else raise ArgumentError, "Unknown comparison query"
      end
    end
  end
end
