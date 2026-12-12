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
      when "active_contacts_page"
        User.active.where.not(email: nil).order(id: :asc).offset(1).limit(2).select(:id, :email).to_a
      when "scopes_first" then User.active.for_company(1).where.not(email: nil).order(id: :desc).limit(1).to_a
      when "scopes_last" then User.where.not(id: 42).order(:id).limit(1).for_company(2).active.to_a
      when "not_null" then User.where.not(email: nil).order(:id).to_a
      when "excluded_ids" then User.where.not(id: [42, 43]).order(:id).to_a
      when "exclude_nothing" then User.where.not(id: []).order(:id).to_a
      when "excluded_companies" then User.where.not(company_id: 1..2).order(:id).to_a
      when "inclusive_range" then User.where(id: 43..45).order(:id).to_a
      when "exclusive_range" then User.where(id: 43...45).order(:id).to_a
      when "endless_range" then User.where(id: 44..).order(:id).to_a
      when "beginless_range" then User.where(id: ..43).order(:id).to_a
      when "nullable_emails" then User.where(email: [nil, "sam@example.com"]).order(:id).to_a
      when "no_users" then User.none.to_a
      when "empty_ids" then User.where(id: []).order(:id).to_a
      when "active_posts" then Post.where(user_id: User.where(active: true).select(:id)).order(:id).to_a
      when "inactive_posts" then Post.where.not(user_id: User.where(active: true).select(:id)).order(:id).to_a
      when "no_author_posts" then Post.where(user_id: User.none.select(:id)).order(:id).to_a
      when "either_condition" then User.for_company(1).or(User.where(email: nil)).order(:id).to_a
      when "both_conditions" then User.for_company(2).and(User.active).order(:id).to_a
      when "merged_clauses"
        left = User.where(active: false).order(company_id: :desc).select(:id).limit(1)
        right = User.active.order(id: :desc).select(:email).limit(2)
        left.merge(right).to_a
      when "replaced_condition" then User.active.for_company(2).rewhere(active: false).order(:id).to_a
      when "without_filters" then User.active.for_company(2).unscope(:where).order(:id).to_a
      when "without_active" then User.active.for_company(2).unscope(where: :active).order(:id).to_a
      when "without_order_limit" then User.active.order(id: :desc).limit(1).except(:order, :limit).order(:id).to_a
      when "ordered" then User.order(active: :asc).order(id: :desc).to_a
      when "reordered" then User.order(active: :asc).reorder(id: :desc).to_a
      when "reversed" then User.order(active: :asc, id: :desc).reverse_order.to_a
      when "reversed_default" then User.all.reverse_order.to_a
      when "partial_users" then User.select(:id, :email).order(:id).to_a
      when "aliased_users" then User.select(id: :user_id, email: :contact).order(:id).to_a
      when "reselected_users" then User.select(:id, :email).reselect(:first_name).order(:id).to_a
      when "restored_users"
        users = User.select(:id, :email).order(:id)
        (candidate ? users.reselect : users.reselect(User.arel_table[Arel.star])).to_a
      when "user_summaries"
        sql = "COALESCE(bio, ?) AS summary"
        expression = candidate ? ValueRecord::SqlExpression.new(sql, "none") : Arel.sql(sql, "none")
        User.active.select(:id, expression).order(:id).to_a
      when "distinct_companies" then User.select(:company_id).distinct.order(:company_id).to_a
      when "repeated_companies" then User.select(:company_id).distinct.distinct(false).order(:company_id).to_a
      when "incompatible_or" then User.limit(1).or(User.limit(2)).to_a
      when "incompatible_and" then User.limit(1).and(User.limit(2)).to_a
      when "raw_where" then User.where("active = TRUE").order(:id).limit(1).to_a
      when "raw_select" then User.select("UPPER(email) AS contact").order(:id).limit(1).to_a
      when "raw_order" then User.order("id DESC").limit(1).to_a
      when "mismatched_predicate_probe"
        users = User.where(active: true)
        users = users.where.not(email: nil) unless candidate
        users.order(id: :asc).to_a
      else raise KeyError, "Unknown comparison query"
      end
    end
  end
end
