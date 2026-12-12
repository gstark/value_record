# frozen_string_literal: true

module ValueRecord
  class Error < StandardError
  end

  class ConfigurationError < Error
  end

  class ConnectionError < Error
  end

  class ConnectionTimeoutError < ConnectionError
  end

  class ConnectionClosedError < ConnectionError
  end

  class RecordNotFound < Error
  end
end
