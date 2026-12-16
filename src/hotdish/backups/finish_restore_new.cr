module Hotdish
  module Backups
    class FinishRestoreNew
      TAILSCALE_KEY_PATH = "/root/.hotdish-ts-key"

      def initialize(@vm_id : Int64, @name : String, @address_id : Int64?, @host : Host, @backup_id : Int64, @actor : Audit::Actor, @reporter : Jobs::Reporter)
      end

      def call(& : -> HostTypes::NetworkSpec?) : Nil
        network = yield
        finish_network(network) if network
        uuid = @host.domain(@name).try(&.uuid)
        Hotdish.db.writer.exec("UPDATE vms SET status = 'ready', uuid = ?, updated_at = unixepoch() WHERE id = ?", uuid, @vm_id)
        @address_id.try { |id| VMs::IpPool.mark_used(id) }
        VMs::IpPool.mark_reserved_used(@vm_id)
        join_tailscale
        VMs::Limits.reapply(@host, @vm_id, @reporter)
        Audit.record("backup.restored", @actor, target: "vm:#{@name}", details: {"backup_id" => @backup_id.to_s, "mode" => "new"})
      rescue ex
        Hotdish.db.writer.exec("UPDATE vms SET status = 'failed', updated_at = unixepoch() WHERE id = ?", @vm_id)
        unless ex.is_a?(Jobs::Cancelled)
          Audit.record("backup.restored", @actor, target: "vm:#{@name}", details: {"backup_id" => @backup_id.to_s, "mode" => "new", "error" => ex.message.to_s}, result: Audit::Result::Failed)
        end
        raise ex
      end

      private def finish_network(network : HostTypes::NetworkSpec) : Nil
        vm = VMs::Repo.find?(@vm_id) || return
        if network.uses_ipv6? || network.addresses.size > 1
          @reporter.phase("locking the vm to its addresses")
          @host.set_ip_filter(vm.name, network.mac, network.addresses)
        end
        VMs::Service.finish_extras(@host, vm, network, @reporter, false)
      end

      private def join_tailscale : Nil
        key = Tailscale.auth_key_for(@name)
        unless key
          @reporter.log("no tailscale key configured, the restored VM isn't on the tailnet")
          return
        end
        begin
          @host.write_file(@name, TAILSCALE_KEY_PATH, key, 0o600)
          result = @host.exec(@name, ["tailscale", "up", "--auth-key=file:#{TAILSCALE_KEY_PATH}", "--hostname=#{@name}"], timeout: 120.seconds)
          @reporter.log(result.success? ? "joined the tailnet" : "tailscale up failed with exit #{result.exit_code}")
        ensure
          begin
            @host.exec(@name, ["rm", "-f", TAILSCALE_KEY_PATH], timeout: 30.seconds)
          rescue ex
            @reporter.log("couldn't remove the tailscale key file from #{@name}: #{ex.message}")
          end
        end
      rescue ex
        @reporter.log("couldn't join the tailnet: #{ex.message}")
      end
    end
  end
end
