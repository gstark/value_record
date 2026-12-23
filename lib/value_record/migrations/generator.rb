# frozen_string_literal: true

require "fileutils"

module ValueRecord
  module Migrations
    module Generator
      class << self
        def generate(name, path:, now: Time.now.utc)
          snake_name = normalize_name(name)
          class_name = MigrationFile.class_name_for(snake_name)
          existing = MigrationFile.load_all(path)
          if (duplicate = existing.find { |file| file.class_name == class_name })
            raise DuplicateClassNameError, "#{duplicate.path} already defines #{class_name}"
          end

          timestamp = now.getutc.strftime("%Y%m%d%H%M%S").to_i
          version = [timestamp, existing.last&.version.to_i + 1].max
          FileUtils.mkdir_p(path)
          file_path = File.join(path, "#{version}_#{snake_name}.rb")
          File.write(file_path, template(class_name), mode: "wx")
          file_path
        end

        private

        def normalize_name(name)
          raise ArgumentError, "Migration name must be a String or Symbol" unless name.is_a?(String) || name.is_a?(Symbol)

          snake_name = name.to_s.strip
            .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
            .gsub(/([a-z\d])([A-Z])/, '\1_\2')
            .tr(" -", "_").squeeze("_").delete_prefix("_").delete_suffix("_").downcase
          return snake_name if /\A[a-z][a-z0-9_]*\z/.match?(snake_name)

          raise ArgumentError, "Invalid migration name: #{name.inspect}"
        end

        def template(class_name)
          <<~RUBY
            # frozen_string_literal: true

            class #{class_name} < ValueRecord::Migrations::Migration
              def up
              end

              def down
              end
            end
          RUBY
        end
      end
    end
  end
end
