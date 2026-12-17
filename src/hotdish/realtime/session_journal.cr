module Hotdish
  module Realtime
    module SessionJournal
      def self.finish(id : Int64) : Nil
        Recordings.finish(id) if id > 0
      rescue error
        Log.error(exception: error) { "couldn't record the end of session #{id}" }
      end
    end
  end
end
