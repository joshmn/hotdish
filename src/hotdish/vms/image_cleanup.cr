module Hotdish
  module VMs
    class ImageCleanup
      def clean_up(file : String) : Nil
        Hosts.all.each do |host|
          next unless host.online? && host.supports?("images")
          host.delete_image(file)
        rescue error : Host::NotFound
        rescue error : Host::Error
          Log.info { "couldn't delete #{file} from #{host.name}, left it there: #{error.message}" }
        end
      end
    end
  end
end
