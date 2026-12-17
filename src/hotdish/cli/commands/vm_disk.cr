module Hotdish
  module CLI
    module Commands
      class VmDisk
        def initialize(@options : Args::VMDisk)
        end

        def call : Int32
          api = ClientCommands.client
          path = "/api/v1/vms/#{URI.encode_path_segment(@options.name)}/disks"
          disk = @options.disk
          if @options.action == "list" || disk.nil?
            return ClientCommands.show(api.get(path), @options.json) { |json| VmOutput.new.disks_text(@options.name, json) }
          end
          disk_path = "#{path}/#{URI.encode_path_segment(disk)}"
          response = case @options.action
                     when "add"    then api.post(path, {"name" => disk, "size_gb" => @options.size_gb})
                     when "grow"   then api.post("#{disk_path}/grow", {"size_gb" => @options.size_gb})
                     when "format" then api.post("#{disk_path}/format")
                     else
                       unless @options.yes
                         raise Failure.new("there's no terminal to ask on, so removing a disk needs --yes") unless STDIN.tty?
                         typed = Prompt.line("removing #{disk} erases everything on it. type #{disk} to remove it: ")
                         raise Failure.new("that isn't the disk's name, nothing was removed") unless typed.strip == disk
                       end
                       api.post("#{disk_path}/remove", {"confirm_name" => disk})
                     end
          if @options.json
            puts response.to_pretty_json
          elsif message = response["message"]?.try(&.as_s?)
            puts message
          else
            puts "removed #{disk} from #{@options.name}"
          end
          0
        end
      end
    end
  end
end
