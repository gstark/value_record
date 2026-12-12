# frozen_string_literal: true

# Adapted from Ruby on Rails v8.1.4.1 (commit 3f290b759c8e2ffe7c257951b1255740751355e4)
# Source: activerecord/lib/arel.rb
# License: MIT (see THIRD_PARTY_NOTICES.md)
# Local changes: Namespaced under ValueRecord::Arel, removed the global engine, and ordered requires alphabetically.

require "value_record/arel/alias_predication"
require "value_record/arel/attributes/attribute"
require "value_record/arel/bind_value"
require "value_record/arel/collectors/bind"
require "value_record/arel/collectors/composite"
require "value_record/arel/collectors/plain_string"
require "value_record/arel/collectors/sql_string"
require "value_record/arel/compiler"
require "value_record/arel/delete_manager"
require "value_record/arel/errors"
require "value_record/arel/expressions"
require "value_record/arel/factory_methods"
require "value_record/arel/insert_manager"
require "value_record/arel/nodes"
require "value_record/arel/order_predications"
require "value_record/arel/predications"
require "value_record/arel/quoter"
require "value_record/arel/select_manager"
require "value_record/arel/table"
require "value_record/arel/tree_manager"
require "value_record/arel/update_manager"
require "value_record/arel/visitors"
require "value_record/arel/write_compiler"

module ValueRecord
  module Arel
    def self.sql(raw_sql, retryable: false)
      return raw_sql if raw_sql.is_a?(Nodes::SqlLiteral)

      Nodes::SqlLiteral.new(raw_sql, retryable: retryable)
    end

    def self.star
      sql("*", retryable: true)
    end

    def self.arel_node?(value)
      value.is_a?(Nodes::Node) || value.is_a?(Attributes::Attribute) || value.is_a?(Nodes::SqlLiteral)
    end

    def self.fetch_attribute(value, &block)
      return if value.is_a?(String)

      value.fetch_attribute(&block)
    end
  end
end
