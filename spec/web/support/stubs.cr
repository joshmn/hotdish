module Hotdish
  module Tailscale
    class Client
      def find_by_hostname(name : String) : Nil
      end

      def delete_device(id : String) : Nil
      end
    end

    def self.auth_key_for(vm_name : String) : String?
      nil
    end

    def self.client? : Client?
      nil
    end

    def self.reset_stub! : Nil
    end
  end

  module Monitoring
    record Alert,
      id : Int64,
      rule_key : String,
      subject : String,
      message : String,
      started_at : Int64,
      acknowledged_at : Int64? do
      def acknowledged? : Bool
        !acknowledged_at.nil?
      end
    end

    class_property host_stats : HostTypes::HostStats? = nil
    class_property vm_stats = {} of String => HostTypes::DomainStats
    class_property points = {} of String => Array({Int64, Float64})
    class_property temperature_names = [] of String

    def self.temperature_metrics(host_id : Int64) : Array(String)
      temperature_names
    end

    def self.latest_host(host_id : Int64) : HostTypes::HostStats?
      host_stats
    end

    def self.latest_vm(name : String) : HostTypes::DomainStats?
      vm_stats[name]?
    end

    def self.history(host_id : Int64, subject : String, metric : String, range : Time::Span) : Array({Int64, Float64})
      points["#{subject}|#{metric}"]? || [] of {Int64, Float64}
    end

    module Alerts
      class_property firing_alerts = [] of Alert

      def self.firing : Array(Alert)
        firing_alerts
      end

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
      end

      def self.resolve(rule_key : String, subject : String) : Nil
      end

      def self.reset_stub! : Nil
        firing_alerts.clear
      end
    end
  end
end
