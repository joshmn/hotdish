require "./errors"
require "./password"

module Hotdish
  module VMs
    module Passwords
      record State, kind : String?, changed_at : Int64?, ssh : Bool do
        def set? : Bool
          kind == "set"
        end

        def removed? : Bool
          kind == "removed"
        end
      end

      def self.hash_from(password : String?, password_hash : String?) : String?
        if password && password_hash
          raise ValidationError.new("send either password or password_hash, not both")
        end
        return Password.hash(password) if password
        return Password.check_hash!(password_hash) if password_hash
        nil
      end

      def self.record(vm_id : Int64, kind : String, ssh : Bool? = nil) : Nil
        if ssh.nil?
          Hotdish.db.writer.exec("UPDATE vms SET password_state = ?, password_changed_at = unixepoch() WHERE id = ?", kind, vm_id)
        else
          Hotdish.db.writer.exec("UPDATE vms SET password_state = ?, password_changed_at = unixepoch(), password_ssh = ? WHERE id = ?", kind, ssh ? 1 : 0, vm_id)
        end
      end

      def self.forget(vm_id : Int64) : Nil
        Hotdish.db.writer.exec("UPDATE vms SET password_state = NULL, password_changed_at = NULL, password_ssh = 0 WHERE id = ?", vm_id)
      end

      def self.state(vm_id : Int64) : State
        Hotdish.db.reader.query_one?("SELECT password_state, password_changed_at, password_ssh FROM vms WHERE id = ?", vm_id) do |rs|
          State.new(rs.read(String?), rs.read(Int64?), rs.read(Int64) == 1)
        end || State.new(nil, nil, false)
      end
    end
  end
end
