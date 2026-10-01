require "../audit"
require "../events"

module Hotdish
  module VMs
    module IsoAgent
      def self.pending_names(host_id : Int64) : Set(String)
        Hotdish.db.reader.query_all(<<-SQL, host_id, as: String).to_set
          SELECT v.name FROM vm_iso_installs i JOIN vms v ON v.id = i.vm_id
          WHERE v.host_id = ? AND i.agent_seen_at IS NULL
          SQL
      end

      alias Summary = NamedTuple(iso: String, drivers: String?, firmware: String, windows: Bool, tpm: Bool, osinfo: String, guest_agent: Bool, ejected: Bool)

      def self.summary(vm_id : Int64) : Summary?
        Hotdish.db.reader.query_one?(<<-SQL, vm_id) do |rs|
          SELECT iso_name, drivers_iso_name, firmware, windows, tpm, osinfo, agent_seen_at IS NOT NULL, ejected_at IS NOT NULL
          FROM vm_iso_installs WHERE vm_id = ?
          SQL
          {iso: rs.read(String), drivers: rs.read(String?), firmware: rs.read(String), windows: rs.read(Int64) == 1, tpm: rs.read(Int64) == 1,
           osinfo: rs.read(String), guest_agent: rs.read(Int64) == 1, ejected: rs.read(Int64) == 1}
        end
      end

      def self.answered(host_id : Int64, name : String) : Bool
        changed = Hotdish.db.writer.exec(<<-SQL, host_id, name).rows_affected
          UPDATE vm_iso_installs SET agent_seen_at = unixepoch()
          WHERE agent_seen_at IS NULL AND vm_id = (SELECT id FROM vms WHERE host_id = ? AND name = ?)
          SQL
        return false if changed == 0
        Audit.record("vm.guest_agent_found", Audit::Actor.system, name, {"note" => "the QEMU guest agent answered for the first time"})
        Hotdish.db.reader.query_one?("SELECT status, desired_state FROM vms WHERE host_id = ? AND name = ?", host_id, name, as: {String, String}).try do |(status, desired)|
          Events.publish("vm:#{name}", "state", {status: status, desired_state: desired, guest_agent: true})
        end
        true
      end
    end
  end
end
