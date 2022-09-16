module Hotdish
  module Auth
    class Error < Exception
    end

    class ValidationError < Error
    end

    class LockedError < Error
    end
  end
end
