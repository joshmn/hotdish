require "./errors"

module Hotdish
  module VMs
    module Intake
      def self.accepts?(host_id : Int64) : Bool
        (Hotdish.db.reader.query_one?("SELECT accepts_new_vms FROM hosts WHERE id = ?", host_id, as: Int64) || 1_i64) != 0
      end

      def self.closed_ids : Set(Int64)
        Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE accepts_new_vms = 0", as: Int64).to_set
      end

      def self.message(name : String) : String
        "#{name} isn't taking new VMs. Turn on Accept new VMs on its Settings tab to use it."
      end

      def self.check!(host_id : Int64, name : String) : Nil
        raise ValidationError.new(message(name)) unless accepts?(host_id)
      end

      def self.set(host_id : Int64, on : Bool, actor : Audit::Actor) : String
        name = Hotdish.db.reader.query_one?("SELECT name FROM hosts WHERE id = ?", host_id, as: String) || raise NotFoundError.new("that host doesn't exist")
        Hotdish.db.writer.exec("UPDATE hosts SET accepts_new_vms = ? WHERE id = ?", on ? 1 : 0, host_id)
        Audit.record("host.accepts_vms", actor, target: "host:#{name}", details: {"on" => on ? "on" : "off"})
        name
      end
    end
  end
end
