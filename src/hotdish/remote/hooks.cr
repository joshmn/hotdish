require "./remote"
require "./protocol"

module Hotdish
  module Remote
    module Hooks
      class_property agent_job : Proc(Int64, Int64, Protocol::JobEvent, Nil) = ->(_host_id : Int64, _job_row : Int64, _event : Protocol::JobEvent) { }
      class_property host_connected : Proc(Int64, Nil) = ->(_host_id : Int64) { }

      def self.rollup_hour(hour_start : Int64) : Nil
        {% begin %}
          {% method = Hotdish::Monitoring::Rollup.class.methods.find { |candidate| candidate.name == "write_hour" } %}
          {% if method && method.args.first.restriction.stringify == "Time" %}
            Monitoring::Rollup.write_hour(Time.unix(hour_start))
          {% else %}
            Monitoring::Rollup.write_hour(hour_start)
          {% end %}
        {% end %}
      end

      def self.reconcile_host(host_id : Int64) : Nil
        VMs::Reconciler.reconcile_host(host_id)
      end
    end
  end
end
