require "./errors"
require "./vm"

module Hotdish
  module VMs
    module GuestNetwork
      def self.managed?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one?("SELECT network_managed FROM vms WHERE id = ?", vm_id, as: Int64) != 0
      end

      def self.take(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET network_managed = 1, updated_at = unixepoch() WHERE id = ?", vm_id)
      end

      def self.refusal(name : String, what : String) : String
        "#{name} still runs the network settings it came with, so Hot Dish can't #{what}. Press Take over on its Network tab first"
      end

      def self.require!(vm : VM, what : String) : Nil
        raise ValidationError.new(refusal(vm.name, what)) unless managed?(vm.id)
      end
    end
  end
end
