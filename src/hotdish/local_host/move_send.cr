module Hotdish
  class LocalHost < Host
    class MoveSend
      def initialize(@host : LocalHost)
      end

      def move_send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
        unless request.probe?
          name = request.vm_name
          MoveStaging.new.check_move_name!(name)
          info = @host.domain(name) || raise NotFound.new("no VM named #{name} on #{@host.name}")
          raise Error.new("#{name} is still running on #{@host.name}, it has to be off before its disk can be copied") unless info.state.shut_off?
          if request.files.empty?
            path = request.disk_path || raise Error.new("the panel didn't say which disk to send")
            raise Error.new("#{path} isn't #{name}'s disk, refusing to send it") unless @host.disk_inventory.disk_sources(name).includes?(path)
          else
            owned = DiskOwner.files(name) + DiskPlaces.for(name).map(&.source)
            request.files.each do |file|
              MoveStaging.new.move_name!(name, file.name)
              unless owned.includes?(file.path) && File.basename(DiskPlaces.home(name, file.path)) == file.name
                raise Error.new("#{file.path} isn't one of #{name}'s disk files, refusing to send it")
              end
            end
          end
          @host.disk_settler.reclaim_disks(name)
        end
        MoveWire.send(request, reporter)
      end
    end
  end
end
