# frozen_string_literal: true

module ValueRecord
  module Associations
    module Naming
      UNINFLECTED = /(?:\A|_)(?:series|species)\z/
      IE_PLURALS = /(?:\A|_)(?:
        aunt|badd|bean|best|bird|boog|book|brown|cadd|
        (?:kilo)?calor|coll|cook|cut|d|food|freeb|gen|goal|good|group|
        hipp|hom|hood|ind|junk|kidd|l|mov|newb|old|p|pix|plush|prair|
        road|rook|room|self|slush|smooth|sort|sweet|t|talk|tech|und|
        vegg|walk|zomb
      )ies\z/x
      SILENT_E_CHES = /(?:(?<![eo])a|(?:\A|_)(?:ni|cli|qui|fi|microfi|psy|avalan|tran|cre|brio))ches\z/
      ES_PLURALS = /(?:ss|[^aeiou_]us|x|zz|tz|ch|sh)es\z/
      private_constant :UNINFLECTED, :IE_PLURALS, :SILENT_E_CHES, :ES_PLURALS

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
        return word if word.match?(UNINFLECTED)
        return word.delete_suffix("zes") if word.match?(/(?:\A|_)quizzes\z/)
        return word.delete_suffix("s") if word.match?(IE_PLURALS)
        return word.delete_suffix("ies") + "y" if word.match?(/[^aeiou]ies\z/)
        return word.delete_suffix("s") if word.match?(SILENT_E_CHES)
        return word.delete_suffix("es") if word.match?(ES_PLURALS)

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
