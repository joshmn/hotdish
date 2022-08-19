module Hotdish
  module Tailscale
    record Device, id : String, hostname : String, addresses : Array(String), online : Bool, last_seen : String?

    class Client
      getter devices = [] of Device
      getter deleted = [] of String

      def find_by_hostname(name : String) : Device?
        devices.find { |device| device.hostname == name }
      end

      def delete_device(id : String) : Nil
        @deleted << id
      end
    end

    class_property stub_key : String? = "tskey-auth-spec"
    class_property stub_client : Client? = nil
    class_getter minted = [] of String

    def self.auth_key_for(vm_name : String) : String?
      @@minted << vm_name
      stub_key
    end

    def self.client? : Client?
      stub_client
    end

    def self.reset_stub! : Nil
      @@stub_key = "tskey-auth-spec"
      @@stub_client = nil
      @@minted.clear
    end
  end

  module Monitoring
    module Alerts
      record Call, kind : String, rule_key : String, subject : String, message : String, host_id : Int64?

      class_getter calls = [] of Call

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
        @@calls << Call.new("fire", rule_key, subject, message, host_id)
      end

      def self.resolve(rule_key : String, subject : String) : Nil
        @@calls << Call.new("resolve", rule_key, subject, "", nil)
      end

      def self.reset_stub! : Nil
        @@calls.clear
      end
    end
  end
end
