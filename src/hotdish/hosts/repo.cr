module Hotdish
  module Hosts
    module Repo
      def self.name?(id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String)
      end
    end
  end
end
