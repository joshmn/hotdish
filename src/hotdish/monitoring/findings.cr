module Hotdish
  module Monitoring
    class Findings
      getter bad = {} of String => {String, Int64?}
      getter hold = Set(String).new
      getter scope : Set(Int64)? = nil

      def initialize(@scope : Set(Int64)? = nil)
      end

      def add(subject : String, message : String, host_id : Int64? = nil) : Nil
        @bad[subject] = {message, host_id}
      end

      def keep(subject : String) : Nil
        @hold << subject
      end
    end
  end
end
