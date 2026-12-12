# frozen_string_literal: true

module ValueRecord
  class Adapter
    SPECIAL_FLOATS = {"Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY, "NaN" => Float::NAN}.freeze
    private_constant :SPECIAL_FLOATS

    def self.from_config(config, connector: nil)
      new(ConnectionProvider.from_config(config, connector:))
    end

    def self.from_connection(connection)
      new(ConnectionProvider.from_connection(connection))
    end

    attr_reader :provider

    def initialize(provider)
      raise ConfigurationError, "Expected a ValueRecord::ConnectionProvider" unless provider.is_a?(ConnectionProvider)

      @provider = provider
    end

    def owned?
      provider.owned?
    end

    def closed?
      provider.closed?
    end

    def close
      provider.close
    end

    def with_connection(&block)
      provider.with_connection(&block)
    end

    def execute(sql, binds = [])
      with_connection do |connection|
        result = connection.exec_params(sql, binds.map { |value| encode(value) })
        extract_result(result)
      rescue => error
        raise unless defined?(PG::Error) && error.is_a?(PG::Error)

        diagnostics = error.result if error.respond_to?(:result)
        raise translate_error(error, diagnostics)
      ensure
        result&.clear
        diagnostics&.clear unless diagnostics.equal?(result)
      end
    end

    def quote_ident(name)
      %("#{name.to_s.gsub('"', '""')}")
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def extract_result(result)
      columns = Array.new(result.nfields) do |i|
        Result::Column.new(result.fname(i).freeze, result.ftype(i), result.fformat(i), result.fmod(i))
      end
      rows = Array.new(result.ntuples) do |row|
        columns.map.with_index { |column, i| decode(result.getvalue(row, i), column.oid) }.freeze
      end
      Result.new(columns, rows, result.cmd_tuples)
    end

    def translate_error(error, result)
      sqlstate = result&.error_field(PG::PG_DIAG_SQLSTATE)
      constraint = result&.error_field(PG::PG_DIAG_CONSTRAINT_NAME)
      sqlstate = nil unless /\A[A-Z0-9]{5}\z/.match?(sqlstate)
      constraint = nil unless /\A[a-zA-Z_][a-zA-Z_0-9]*\z/.match?(constraint)

      klass = error_class(error, sqlstate)
      kind = klass.name.split("::").last.gsub(/([a-z])([A-Z])/, '\1 \2').downcase
      details = []
      details << "SQLSTATE #{sqlstate}" if sqlstate
      details << "constraint: #{constraint}" if constraint
      message = "PostgreSQL #{kind}"
      message += " (#{details.join(", ")})" unless details.empty?
      return klass.new(message) if klass == ConnectionError

      klass.new(message, sqlstate:, constraint_name: constraint)
    end

    def error_class(error, sqlstate)
      return ConnectionError if error.is_a?(PG::ConnectionBad) || error.is_a?(PG::UnableToSend)

      case sqlstate
      when /\A08/, "57P01", "57P02", "57P03" then ConnectionError
      when "23505" then UniqueViolation
      when "23502" then NotNullViolation
      when "23503" then ForeignKeyViolation
      when "23514" then CheckViolation
      when /\A23/ then ConstraintViolation
      when "40001" then SerializationFailure
      when "40P01" then DeadlockDetected
      when "57014" then QueryCanceled
      when /\A42/ then InvalidStatementError
      else StatementError
      end
    end

    def encode(value)
      case value
      when nil then nil
      when true then "t"
      when false then "f"
      else value.to_s
      end
    end

    def decode(value, oid)
      return if value.nil?

      case oid
      when 16 then value == "t"
      when 20, 21, 23 then Integer(value, 10)
      when 700, 701 then SPECIAL_FLOATS.fetch(value) { Float(value) }
      else value.encode(Encoding::UTF_8).freeze
      end
    end
  end
end
