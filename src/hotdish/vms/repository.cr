require "../database"

module Hotdish
  module VMs
    class Repository
      record NewVM,
        host_id : Int64,
        name : String,
        mac : String,
        image_id : Int64,
        vcpus : Int32,
        ram_mb : Int64,
        disk_gb : Int64,
        baseline : Bool,
        protected : Bool,
        username : String = "",
        uuid : String? = nil,
        script_id : Int64? = nil,
        desired_state : String = "running",
        status : String = "provisioning",
        origin : String = "built",
        network_managed : Bool = true,
        import_report : String? = nil,
        notes : String = ""

      def initialize(@db : DB::Connection | DB::Database)
      end

      def insert(vm : NewVM) : Int64
        @db.exec(<<-SQL, vm.host_id, vm.name, vm.mac, vm.image_id, vm.vcpus, vm.ram_mb, vm.disk_gb, vm.baseline ? 1 : 0, vm.protected ? 1 : 0, vm.username, vm.uuid, vm.script_id, vm.desired_state, vm.status, vm.origin, vm.network_managed ? 1 : 0, vm.import_report, vm.notes).last_insert_id
          INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, baseline, protected,
                           username, uuid, script_id, desired_state, status, origin, network_managed, import_report, notes)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
      end
    end
  end
end
