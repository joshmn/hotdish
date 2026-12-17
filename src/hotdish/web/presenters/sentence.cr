module Hotdish
  module Web
    module Presenters
      module Sentence
        def self.format(message : String?, known_names : Set(String)? = nil) : String
          text = (message || "no reason was given").strip
          return text if text.empty?
          if word = first_word(text)
            known = known_names ? known_names.includes?(word) : known_name?(word)
            text = text[0].upcase + text[1..] unless known
          end
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.batch(messages : Array(String) | Array(String?)) : Hash(String?, String)
          words = messages.compact_map do |message|
            text = (message || "no reason was given").strip
            first_word(text) unless text.empty?
          end.uniq!
          names = sentence_names(words)
          messages.each_with_object({} of String? => String) { |message, result| result[message] = format(message, names) }
        end

        private def self.sentence_names(words : Array(String)) : Set(String)
          return Set(String).new if words.empty?
          placeholders = words.map { "?" }.join(", ")
          Hotdish.db.reader.query_all("SELECT name FROM hosts WHERE name IN (#{placeholders}) UNION SELECT name FROM vms WHERE name IN (#{placeholders})", args: words + words, as: String).to_set
        rescue
          Set(String).new
        end

        private def self.first_word(text : String) : String?
          word = text.split(/\s/, 2).first.sub(/('s|[.,:;!?])+\z/, "")
          word if word.matches?(/\A[a-z]+(['-][a-z]+)*\z/)
        end

        private def self.known_name?(word : String) : Bool
          !Hotdish.db.reader.query_one?("SELECT 1 FROM hosts WHERE name = ? UNION ALL SELECT 1 FROM vms WHERE name = ? LIMIT 1", word, word, as: Int64).nil?
        rescue
          false
        end
      end
    end
  end
end
