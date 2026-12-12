# frozen_string_literal: true

require "support/test_database"

module TestSupport
  module Fixtures
    DATA = {
      companies: [
        {id: 1, name: "North Press", slug: "north-press", industry: "Publishing", active: true},
        {id: 2, name: "Oak Studio", slug: "oak-studio", industry: "Design", active: true},
        {id: 3, name: "Field Labs", slug: "field-labs", industry: nil, active: false}
      ],
      users: [
        {id: 42, company_id: 1, first_name: "Sam", last_name: "Rivera", email: "sam@example.com",
         active: true, lock_version: 0, bio: "Editor"},
        {id: 43, company_id: 1, first_name: "Alex", last_name: "Lee", email: "alex@example.com",
         active: true, lock_version: 2, bio: nil},
        {id: 44, company_id: 2, first_name: "Alex", last_name: "Lee", email: "lee@example.com",
         active: false, lock_version: 0, bio: "Designer"},
        {id: 45, company_id: 2, first_name: "Ari", last_name: "Patel", email: nil,
         active: true, lock_version: 1, bio: "Illustrator"},
        {id: 46, company_id: nil, first_name: "Jo", last_name: "Kim", email: "jo@example.com",
         active: true, lock_version: 0, bio: nil}
      ],
      posts: [
        {id: 1, user_id: 42, title: "News", body: "First edition", published: true,
         published_at: Time.utc(2025, 2, 1).freeze, lock_version: 2},
        {id: 2, user_id: 42, title: "Draft", body: nil, published: false, published_at: nil, lock_version: 0},
        {id: 3, user_id: 43, title: "News", body: "Second edition", published: true,
         published_at: Time.utc(2025, 2, 2).freeze, lock_version: 1},
        {id: 4, user_id: 44, title: "Notes", body: "In progress", published: false, published_at: nil, lock_version: 0}
      ]
    }.transform_values do |rows|
      rows.map.with_index(1) do |row, day|
        row.merge(created_at: Time.utc(2025, 1, day).freeze, updated_at: Time.utc(2025, 1, day, 12).freeze).freeze
      end.freeze
    end.freeze

    def self.data
      DATA
    end

    def self.seed!(conn)
      TestDatabase.reset!(conn)
      data.each do |table, rows|
        columns = rows.first.keys
        parameters = columns.each_index.map { |i| "$#{i + 1}" }
        sql = "INSERT INTO #{table} (#{columns.join(", ")}) VALUES (#{parameters.join(", ")})"
        rows.each { |row| conn.exec_params(sql, row.values_at(*columns)) }
        # Explicit IDs bypass PostgreSQL's identity sequence.
        conn.exec(<<~SQL)
          SELECT setval(pg_get_serial_sequence('#{table}', 'id'), COALESCE(MAX(id), 1)) FROM #{table}
        SQL
      end
      data.transform_values(&:size).freeze
    end
  end
end
