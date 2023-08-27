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

  module Backups
    record Backup,
      id : Int64,
      kind : String,
      status : String,
      size_bytes : Int64?,
      duration_ms : Int64?,
      started_at : Int64

    module Service
      class_property times = {} of Int64 => {Int64?, Int64?}
      class_property listed = [] of Backup

      def self.last_and_next_all(vm_ids : Array(Int64)) : Hash(Int64, {Int64?, Int64?})
        vm_ids.to_h { |id| {id, times[id]? || {nil.as(Int64?), nil.as(Int64?)}} }
      end

      def self.list(vm_id : Int64) : Array(Backup)
        listed
      end
    end
  end
end
