module Hotdish
  module CLI
    class UsageError < Exception
    end

    class HelpRequested < Exception
    end

    class Failure < Exception
    end
  end
end
