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
        super("the download links for this backup ran out before the restore finished. the backup and the vm it came from weren't touched, start the restore again")
      end
    end
  end
end
