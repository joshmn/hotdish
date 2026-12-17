module Hotdish
  module VMs
    class SystemGuard
      def refuse(action : String, actor : Audit::Actor, choice : Systems::Choice, message : String) : NoReturn
        Audit.record(action, actor, choice.id, {"error" => message}, Audit::Result::Failed)
        raise ValidationError.new(message)
      end
    end
  end
end
