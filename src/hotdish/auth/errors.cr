module Hotdish
  module Auth
    class Error < Exception
    end

    class ValidationError < Error
    end

    class LockedError < Error
    end

    class SetupClosedError < Error
    end
  end
end
