module Hotdish
  module S3
    class Error < Exception
    end

    class Cancelled < Error
      def initialize
        super("upload cancelled")
      end
    end

    class Expired < Error
      def initialize
        super("the download links for this backup expired before the restore finished. The backup and the VM it came from weren't touched. Start the restore again")
      end
    end
  end
end
