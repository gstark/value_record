# frozen_string_literal: true

module ValueRecord
  module Migrations
    class Error < ValueRecord::Error
    end

    class DuplicateVersionError < Error
    end

    class DuplicateClassNameError < Error
    end

    class IrreversibleMigrationError < Error
    end

    class UnknownVersionError < Error
    end

    class BaselineError < Error
    end

    class PendingMigrationError < Error
    end

    class DatabaseError < Error
    end

    class SchemaDumpError < Error
    end

    class SchemaLoadError < Error
    end
  end
end
