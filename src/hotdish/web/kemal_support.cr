require "kemal"

module Kemal
  module Exceptions
    class BadRequest < Exception
    end

    class PayloadTooLarge < Exception
    end

    class MethodNotAllowed < Exception
    end
  end

  private def self.setup_trap_signal
  end
end
