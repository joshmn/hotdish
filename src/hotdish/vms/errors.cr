module Hotdish
  module VMs
    Log = ::Log.for("vms")

    class Error < Exception
    end

    class ProtectedError < Error
    end

    class CapacityError < Error
      getter reasons : Array(String)

      def initialize(@reasons : Array(String))
        super(reasons.join("; "))
      end
    end

    class PoolEmptyError < Error
    end

    class ValidationError < Error
    end

    class AgentDeadError < Error
    end

    class NotFoundError < Error
    end

    class BusyError < Error
    end

    def self.unique_violation?(error : Exception) : Bool
      error.message.to_s.includes?("UNIQUE constraint failed")
    end
  end
end
