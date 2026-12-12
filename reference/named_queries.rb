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
      when "north_press_users" then User.joins(:company).where(companies: {name: "North Press"}).order(:id).to_a
      when "active_north_press_users"
        User.joins(:company).where(active: true, companies: {name: "North Press"}).order(:id).to_a
      when "users_joining_posts" then User.joins(:posts).order(:id).to_a
      when "distinct_post_authors" then User.joins(:posts).distinct.order(:id).to_a
      when "users_left_joining_posts" then User.left_joins(:posts).order(:id).to_a
      when "users_with_null_post_id" then User.left_joins(:posts).where(posts: {id: nil}).order(:id).to_a
      when "north_press_posts" then Post.joins(user: :company).where(companies: {name: "North Press"}).order(:id).to_a
      when "companies_with_published_posts"
        Company.joins(users: :posts).where(posts: {published: true}).distinct.order(:id).to_a
      when "users_missing_posts" then User.where.missing(:posts).order(:id).to_a
      when "users_missing_company" then User.where.missing(:company).order(:id).to_a
      when "users_associated_with_posts" then User.where.associated(:posts).distinct.order(:id).to_a
      when "published_post_authors" then User.joins(:posts).merge(Post.published).order(:id).to_a
      when "joined_contacts" then User.joins(:company).select(:id, email: :contact).order(:id).limit(2).to_a
      when "users_joining_company_and_posts" then User.joins(:company, :posts).order(:id).to_a
      when "user_count" then User.count
      when "email_count" then User.count(:email)
      when "active_user_count" then User.where(active: true).count
      when "distinct_company_count" then User.distinct.count(:company_id)
      when "limited_user_count" then User.order(:id).limit(2).count
      when "user_id_sum" then User.sum(:id)
      when "empty_user_id_sum" then User.where(id: 999).sum(:id)
      when "limited_user_id_sum" then User.order(:id).limit(2).sum(:id)
      when "minimum_user_id" then User.minimum(:id)
      when "maximum_user_id" then User.maximum(:id)
      when "average_user_id" then User.average(:id)
      when "average_float_id"
        sql = "id::float8"
        User.average(candidate ? ValueRecord::SqlExpression.new(sql) : Arel.sql(sql))
      when "empty_minimum_user_id" then User.where(id: 999).minimum(:id)
      when "empty_average_user_id" then User.where(id: 999).average(:id)
      when "minimum_first_name" then User.minimum(:first_name)
      when "latest_user_creation" then User.maximum(:created_at)
      when "users_per_company" then User.group(:company_id).count
      when "users_per_company_and_status" then User.group(:company_id, :active).count
      when "companies_with_multiple_users"
        groups = User.group(:company_id)
        sql = "COUNT(*) >= ?"
        (candidate ? groups.having(ValueRecord::SqlExpression.new(sql, 2)) : groups.having(sql, 2)).count
      when "posts_per_author" then User.joins(:posts).group(:id).count
      when "users_per_existing_company" then Company.left_joins(:users).group(:id).count(User.arel_table[:id])
      when "post_id_sum_per_company" then User.joins(:posts).group(:company_id).sum(Post.arel_table[:id])
      when "minimum_user_id_per_company" then User.group(:company_id).minimum(:id)
      when "average_user_id_per_company" then User.group(:company_id).average(:id)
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
