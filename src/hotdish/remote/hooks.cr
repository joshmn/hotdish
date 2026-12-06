require "./remote"
require "./protocol"

module Hotdish
  module Remote
    module Hooks
      class_property agent_job : Proc(Int64, Int64, Protocol::JobEvent, Nil) = ->(_host_id : Int64, _job_row : Int64, _event : Protocol::JobEvent) { }
      class_property host_connected : Proc(Int64, Nil) = ->(_host_id : Int64) { }
      class_property rollup_hour : Proc(Int64, Nil) = ->(hour_start : Int64) { Monitoring::Rollup.write_hour(hour_start); nil }
      class_property reconcile_host : Proc(Int64, Nil) = ->(host_id : Int64) { VMs::Reconciler.reconcile_host(host_id) }
    end
  end
end
