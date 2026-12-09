require "./errors"
require "../settings"
require "../host/types"

module Hotdish
  module VMs
    module HostDefaults
      def self.return_memory?(host_id : Int64) : Bool
        (Hotdish.db.reader.query_one?("SELECT return_memory FROM hosts WHERE id = ?", host_id, as: Int64) || 1_i64) != 0
      end

      def self.set_return_memory(host_id : Int64, on : Bool, actor : Audit::Actor) : String
        name = host_name!(host_id)
        Hotdish.db.writer.exec("UPDATE hosts SET return_memory = ? WHERE id = ?", on ? 1 : 0, host_id)
        Audit.record("host.return_memory", actor, target: "host:#{name}", details: {"on" => on ? "on" : "off"})
        name
      end

      def self.cpu_mode_override(host_id : Int64) : String?
        stored = Hotdish.db.reader.query_one?("SELECT cpu_mode FROM hosts WHERE id = ?", host_id, as: String?)
        stored if stored && HostTypes::CPU_MODES.includes?(stored)
      end

      def self.cpu_mode(host_id : Int64) : String
        cpu_mode_override(host_id) || Settings.string("vm.cpu_mode")
      end

      def self.check_cpu_mode!(mode : String?) : Nil
        return unless mode && !HostTypes::CPU_MODES.includes?(mode)
        raise ValidationError.new("the CPU model must be #{HostTypes::CPU_MODES.join(" or ")}, or empty to follow the default")
      end

      def self.set_cpu_mode(host_id : Int64, mode : String?, actor : Audit::Actor) : String
        check_cpu_mode!(mode)
        name = host_name!(host_id)
        Hotdish.db.writer.exec("UPDATE hosts SET cpu_mode = ? WHERE id = ?", mode, host_id)
        Audit.record("host.cpu_mode", actor, target: "host:#{name}", details: {"cpu_mode" => mode || "default"})
        name
      end

      private def self.host_name!(host_id : Int64) : String
        Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String) || raise NotFoundError.new("that host doesn't exist")
      end
    end
  end
end
