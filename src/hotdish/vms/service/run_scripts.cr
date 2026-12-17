require "../commands/run_scripts"
require "../guest_script_run"
require "../service"

module Hotdish
  module VMs
    module Service
      SCRIPT_LOG_LINES = 2000

      class_property script_seconds : Int32 = 570
      class_property script_exec_cap : Time::Span = 10.minutes

      def self.run_scripts(vm : VM, script_ids : Array(Int64), actor : Audit::Actor) : Int64
        Commands::RunScripts.new(vm, script_ids, actor).call
      end
    end
  end
end
