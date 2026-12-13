# frozen_string_literal: true

require "uri"

module ValueRecord
  class Config
    DEFAULT = Object.new.freeze
    private_constant :DEFAULT

    attr_reader :pool_size, :checkout_timeout, :prepared_statements, :prepared_statement_limit

    def initialize(url: nil, host: nil, port: nil, dbname: nil, user: nil, password: nil,
      pool_size: 5, checkout_timeout: 5.0, connect_timeout: DEFAULT, application_name: DEFAULT,
      prepared_statements: true, prepared_statement_limit: 1000)
      raise ConfigurationError, "Specify a URL or database name" if nil.equal?(url) && !dbname

      unless pool_size.is_a?(Integer) && pool_size.positive?
        raise ConfigurationError, "pool_size must be a positive integer"
      end
      unless prepared_statements.equal?(true) || prepared_statements.equal?(false)
        raise ConfigurationError, "prepared_statements must be true or false"
      end
      unless prepared_statement_limit.is_a?(Integer) && prepared_statement_limit.positive?
        raise ConfigurationError, "prepared_statement_limit must be a positive integer"
      end

      params = nil.equal?(url) ? {} : parse_url(url)
      connect_timeout = params.fetch(:connect_timeout, 5) if connect_timeout.equal?(DEFAULT)
      application_name = params.fetch(:application_name, "value_record") if application_name.equal?(DEFAULT)
      validate_timeout(:checkout_timeout, checkout_timeout)
      validate_timeout(:connect_timeout, connect_timeout) unless connect_timeout.nil?
      unless application_name.nil? || application_name.is_a?(String)
        raise ConfigurationError, "application_name must be a string or nil"
      end

      @pool_size = pool_size
      @checkout_timeout = checkout_timeout
      @prepared_statements = prepared_statements
      @prepared_statement_limit = prepared_statement_limit
      @params = params.merge({host:, port:, dbname:, user:, password:}.compact)
        .merge(connect_timeout:, application_name:)
        .compact.transform_values { |value| value.is_a?(String) ? -value : value }.freeze
      freeze
    end

    def prepared_statements?
      @prepared_statements
    end

    def to_pg_params
      @params.dup
    end

    def inspect
      "#<#{self.class} pool_size=#{pool_size} checkout_timeout=#{checkout_timeout} credentials=[FILTERED]>"
    end
    alias_method :to_s, :inspect

    private

    def parse_url(url)
      raw_url = case url
      when String then url
      when URI::Generic then url.to_s
      else
        raise ConfigurationError, "Invalid PostgreSQL URL"
      end

      uri = URI.parse(raw_url)
      unless raw_url.match?(%r{\Apostgres(?:ql)?://}i) && !uri.fragment
        raise ConfigurationError, "Invalid PostgreSQL URL"
      end

      params = {host: uri.hostname, dbname: uri.path.delete_prefix("/"), user: uri.user, password: uri.password}
        .compact.reject { |_, value| value.empty? }
        .transform_values { |value| URI::DEFAULT_PARSER.unescape(value) }
      params[:port] = uri.port if uri.port
      # PostgreSQL treats a plus sign as data, unlike an HTML form.
      uri.query.to_s.split("&").each do |pair|
        key, value = pair.split("=", 2)
        raise ConfigurationError, "Invalid PostgreSQL URL parameter" if value.nil? || key.empty?

        params[URI::DEFAULT_PARSER.unescape(key).to_sym] = URI::DEFAULT_PARSER.unescape(value)
      end
      params[:connect_timeout] = Integer(params[:connect_timeout], 10) if params.key?(:connect_timeout)
      params
    rescue URI::Error, ArgumentError
      raise ConfigurationError, "Invalid PostgreSQL URL", cause: nil
    end

    def validate_timeout(name, value)
      unless value.is_a?(Numeric) && value.real? && value.finite? && value.positive?
        raise ConfigurationError, "#{name} must be a positive number"
      end
    end
  end
end
