module Hotdish
  module VMs
    class IsoInstallRepository
      def find?(vm_id : Int64) : IsoInstalls::Install?
        Hotdish.db.reader.query_one?("SELECT #{IsoInstalls::COLUMNS} FROM vm_iso_installs WHERE vm_id = ?", vm_id) do |rs|
          IsoInstalls::Install.new(rs.read(Int64), rs.read(Int64?), rs.read(String), rs.read(Int64?), rs.read(String?), rs.read(String),
            rs.read(Int64) == 1, rs.read(Int64) == 1, rs.read(String), rs.read(Int64?), rs.read(Int64?), rs.read(Int64))
        end
      end

      def waiting_for_agent?(vm_id : Int64) : Bool
        find?(vm_id).try { |install| !install.agent_seen? } || false
      end

      def pending_agent_names(host_id : Int64) : Set(String)
        IsoAgent.pending_names(host_id)
      end

      def agent_answered(host_id : Int64, name : String) : Bool
        IsoAgent.answered(host_id, name)
      end
    end
  end
end
