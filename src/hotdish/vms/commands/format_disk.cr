module Hotdish
  module VMs
    module Commands
      class FormatDisk
        def initialize(@vm : VM, @name : String, @actor : Audit::Actor)
        end

        def call : Disks::Outcome
          vm = @vm
          details = {"disk" => @name}
          Service.guarded(vm, @actor, "vm.disk_format", details) do |current|
            disk = DiskRepository.new.find?(current.id, @name) || raise NotFoundError.new("#{current.name} has no disk called #{@name}")
            raise ValidationError.new("#{@name} is already formatted") if disk.formatted
            DiskFilesystem.new.format_refusal(current).try { |reason| raise ValidationError.new(reason) }
            host = Service.host_for(current)
            unless host.agent_ping(current.name)
              if GuestOs.iso?(current)
                raise Error.new("#{current.name} was installed from an ISO, so Hot Dish can only format a disk inside it through the guest agent, and the agent isn't answering. Install qemu-guest-agent inside #{current.name}, or format #{@name} from inside it yourself")
              end
              raise Error.new("#{current.name} has to be running with its guest agent answering before Hot Dish can format #{@name}")
            end
            result = host.exec(current.name, ["/bin/sh", "-c", GuestScripts::DiskFormat.build(@name, DiskFilesystem.new.filesystem_for(current))], timeout: 5.minutes)
            unless result.exit_code == 0
              raise Error.new("couldn't format #{@name}: #{DiskFilesystem.new.guest_reason(result)}")
            end
            Hotdish.db.writer.exec("UPDATE vm_disks SET formatted = 1, pending_start = 0, updated_at = unixepoch() WHERE id = ?", disk.id)
            Repo.publish_state(current.id)
            Disks::Outcome.new(DiskRepository.new.find?(current.id, @name).not_nil!, "Formatted #{@name} and mounted it at #{DataDiskNames.mount_point(@name)}. It mounts there on every boot.")
          end
        end
      end
    end
  end
end
