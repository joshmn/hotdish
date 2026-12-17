module Hotdish
  module Remote
    module PanelMove
      class Readiness
        def target(host_id : Int64) : Target?
          Hotdish.db.reader.query_one?("SELECT id, name, COALESCE(NULLIF(address, ''), NULLIF(connected_from, ''), '') FROM hosts WHERE id = ? AND kind = 'remote'", host_id) do |rs|
            Target.new(rs.read(Int64), rs.read(String), rs.read(String))
          end
        end

        def default_address(target : Target) : String
          address = target.address.strip
          return "" if address.empty?
          address = URI.parse(address).hostname || address if address.includes?("://")
          host = Remote.split_address(Remote.with_port(address))[0]
          "#{Remote.host_for_url(host)}:#{Remote.listen_port}"
        end

        def local_vm_count : Int64
          Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE host_id IN (SELECT id FROM hosts WHERE kind = 'local') AND status != 'deleting'", as: Int64)
        end

        def refusal(host_id : Int64, registry : SessionRegistry = Controller.registry, running : Int32 = Jobs.running_count) : String?
          return "The panel already moved to #{PanelMove.moved_to}." if PanelMove.moved_to
          return "The panel is already moving. Wait for that to finish." if PanelMove.moving?
          kind = Hotdish.db.reader.query_one?("SELECT kind FROM hosts WHERE id = ?", host_id, as: String)
          return "There's no host with that id." unless kind
          return "The panel already runs on this machine." if kind == "local"
          target = target(host_id) || return "There's no host with that id."
          remote = registry.remote?(host_id)
          return "#{target.name} isn't connected. The panel can only move to a host that's online." unless remote && remote.online?
          return "#{target.name} runs an agent that's too old to take the panel. Update its agent first." unless remote.takes_panel?
          if Remote.panel_role.all? && (count = local_vm_count) > 0
            return "This machine runs #{count} #{count == 1 ? "VM" : "VMs"} itself. Move #{count == 1 ? "it" : "them"} to another host first, the panel can only leave a machine that doesn't run VMs."
          end
          return "#{running} #{running == 1 ? "job is" : "jobs are"} still running. Move the panel once #{running == 1 ? "it finishes" : "they finish"}." if running > 0
          nil
        rescue error : Host::Error
          "Couldn't ask that host whether it can take the panel: #{error.message}"
        end
      end
    end
  end
end
