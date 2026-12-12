# frozen_string_literal: true

module ValueRecord
  class Result
    include Enumerable

    Column = Data.define(:name, :oid, :format, :modifier)

    attr_reader :columns, :column_types, :rows, :affected_rows

    def initialize(column_types, rows, affected_rows)
      @columns = column_types.map(&:name).freeze
      @column_types = column_types.freeze
      @rows = rows.freeze
      @affected_rows = affected_rows
      freeze
    end

    def empty?
      rows.empty?
    end

    def length
      rows.length
    end
    alias_method :size, :length

    def each(&block)
      rows.each(&block)
    end

    def hashes
      rows.map { |row| columns.zip(row).to_h.freeze }.freeze
    end
  end
end
