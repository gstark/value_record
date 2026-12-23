# frozen_string_literal: true

module ValueRecord
  module Migrations
    MigrationFile = Data.define(:version, :name, :class_name, :path)
  end
end

# The compact form keeps ValueRecord and ValueRecord::Migrations out of the
# lexical scope that load_class gives to a migration. In the nested form, an
# application constant such as Config or Record resolves to the gem constant.
class ValueRecord::Migrations::MigrationFile
  FILENAME_PATTERN = /\A(\d+)_([a-z0-9_]+)\.rb\z/
  private_constant :FILENAME_PATTERN

  class << self
    def load_all(paths)
      files = Array(paths).map { |path| File.expand_path(path) }.uniq.flat_map { |directory| scan(directory) }
      reject_duplicates(files, :version, ValueRecord::Migrations::DuplicateVersionError)
      reject_duplicates(files, :class_name, ValueRecord::Migrations::DuplicateClassNameError)
      files.sort_by { |file| file.version.to_i }.freeze
    end

    # Active Record stores versions without leading zeros.
    def normalize_version(version)
      Integer(version.to_s, 10).to_s
    end

    def class_name_for(name)
      name.split("_").map(&:capitalize).join
    end

    private

    def scan(directory)
      Dir.glob("*.rb", base: directory).filter_map do |filename|
        match = FILENAME_PATTERN.match(filename)
        next unless match

        new(version: normalize_version(match[1]), name: match[2], class_name: class_name_for(match[2]),
          path: File.join(directory, filename))
      end
    end

    def reject_duplicates(files, attribute, error_class)
      files.group_by(&attribute).each do |value, matches|
        next if matches.one?

        raise error_class, "Migrations share the #{attribute.to_s.tr("_", " ")} #{value}: #{matches.map(&:path).join(", ")}"
      end
    end
  end

  # Each call evaluates the file in a new module, so repeated runs and helper
  # classes with the same name do not collide.
  def load_class
    namespace = Module.new
    namespace.module_eval(File.read(path, encoding: Encoding::UTF_8), path, 1)
    migration_class = find_class(namespace) || find_class(Object)
    return migration_class if migration_class.is_a?(Class) && migration_class < ValueRecord::Migrations::Migration

    raise ValueRecord::Migrations::Error, "Expected #{path} to define #{class_name} < ValueRecord::Migrations::Migration"
  end

  private

  def find_class(scope)
    scope.const_get(class_name, false) if scope.const_defined?(class_name, false)
  rescue NameError
    # A name such as 2fa_codes passes the filename pattern but gives no valid constant.
    nil
  end
end
