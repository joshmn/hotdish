require "json"

module Hotdish
  module Jobs
    record Subject, type : String, id : Int64?, label : String do
      VM              = "vm"
      HOST            = "host"
      BACKUP          = "backup"
      PRIVATE_NETWORK = "private_network"
      FIREWALL        = "firewall"
      IMAGE           = "image"
      HOST_INSTALL    = "host_install"
      ISO             = "iso"

      TYPES = [VM, HOST, BACKUP, PRIVATE_NETWORK, FIREWALL, IMAGE, HOST_INSTALL, ISO]

      def self.vm(id : Int64?, name : String) : Subject
        new(VM, id, name)
      end

      def self.host(id : Int64, name : String? = nil) : Subject
        new(HOST, id, name || host_name(id))
      end

      def self.backup(id : Int64, vm_name : String, started_at : Int64) : Subject
        new(BACKUP, id, backup_label(vm_name, started_at))
      end

      def self.private_network(id : Int64, name : String) : Subject
        new(PRIVATE_NETWORK, id, name)
      end

      def self.firewall(id : Int64, name : String) : Subject
        new(FIREWALL, id, name)
      end

      def self.image(id : Int64, name : String) : Subject
        new(IMAGE, id, name)
      end

      def self.host_install(id : Int64?, label : String) : Subject
        new(HOST_INSTALL, id, label)
      end

      def self.iso(id : Int64, name : String) : Subject
        new(ISO, id, name)
      end

      def self.backup_label(vm_name : String, started_at : Int64) : String
        stamp = Time.unix(started_at).to_s("%Y%m%dT%H%M%SZ")
        vm_name == "_hotdish" ? "panel database backup #{stamp}" : "#{vm_name} backup #{stamp}"
      end

      def self.derive(host_id : Int64, vm_id : Int64?, vm_name : String?) : Subject
        if vm_id
          return vm(vm_id, vm_name || vm_name_for(vm_id) || "vm #{vm_id}")
        end
        return vm(nil, vm_name) if vm_name
        host(host_id)
      end

      def self.host_name(id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", id, as: String) || "host #{id}"
      end

      def self.vm_name_for(id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT name FROM vms WHERE id = ?", id, as: String)
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "type", type
          json.field "id", id
          json.field "label", label
        end
      end
    end
  end
end
