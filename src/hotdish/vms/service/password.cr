require "../commands/remove_password"
require "../commands/reset_password"
require "../guest_password"
require "../service"
require "../passwords"
require "./guest"

module Hotdish
  module VMs
    module Service
      def self.reset_password(vm : VM, password : String?, password_hash : String?, actor : Audit::Actor, generated : Bool = false) : Nil
        Commands::ResetPassword.new(vm, password, password_hash, actor, generated).call
      end

      def self.remove_password(vm : VM, actor : Audit::Actor) : Nil
        Commands::RemovePassword.new(vm, actor).call
      end
    end
  end
end
