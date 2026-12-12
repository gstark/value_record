# frozen_string_literal: true

module ValueRecord
  module Associations
    module Naming
      module_function

      def infer_class_name(macro, name)
        word = name.to_s
        camelize((macro == :has_many) ? singularize(word) : word)
      end

      def camelize(word)
        word.split("_").map(&:capitalize).join.freeze
      end

      def underscore(word)
        word.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      end

      def singularize(word)
        return word.delete_suffix("ies") + "y" if word.match?(/[^aeiou]ies\z/)
        return word.delete_suffix("es") if word.match?(/(?:ss|us|x|z|ch|sh)es\z/)

        word.delete_suffix("s")
      end

      def pluralize(word)
        return word.delete_suffix("y") + "ies" if word.match?(/[^aeiou]y\z/)
        return word + "es" if word.match?(/(?:s|x|z|ch|sh)\z/)

        word + "s"
      end
    end
  end
end
