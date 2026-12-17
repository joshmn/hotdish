module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record RestorePanel,
          target : RestoreTarget,
          vm : ::Hotdish::VMs::VM?,
          readiness : Readiness,
          hosts : Array(HostChoice),
          free_addresses : Array(FreeIp),
          ip_truncated : Bool,
          restore_name : String,
          return_to : String,
          open : Bool do
          def ready? : Bool
            readiness.ready?
          end

          def available_hosts : Array(HostChoice)
            hosts.select(&.available?)
          end

          def can_new? : Bool
            !available_hosts.empty? && !free_addresses.empty?
          end

          def vm_name : String
            target.backup.vm_name
          end
        end
      end
    end
  end
end
