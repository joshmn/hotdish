module Hotdish
  class LocalHost < Host
    class Power
      def initialize(@host : LocalHost)
      end

      def call(name : String, action : HostTypes::PowerAction) : Nil
        case action
        in .start?
          @host.disk_settler.settle_disks(name)
          result = Virsh.run(["start", name])
          raise Virsh.failure(result) unless result.success? || result.stderr.includes?("Domain is already active")
          spawn { @host.run_pending_growth(name) } if @host.growth_pending?(name)
        in .shutdown?
          Virsh.ignoring_not_running(Virsh.run(["shutdown", name]))
        in .force_off?
          Virsh.ignoring_not_running(Virsh.run(["destroy", name]))
        in .reboot?
          Virsh.run!(["reboot", name])
        end
      end
    end
  end
end
