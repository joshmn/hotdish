module Hotdish
  module S3
    class Error < Exception
    end

    class Cancelled < Error
      def initialize
        super("upload cancelled")
      end
    end
  end
end
