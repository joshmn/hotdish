module Hotdish
  class FakeHost < Host
    class State
      getter mutex = Mutex.new
      getter domains = {} of String => FakeDomain
      getter data_disks = {} of String => Hash(String, FakeDataDisk)
      getter checkpoints = {} of String => HostTypes::ChainParent
      getter random : Random::PCG32
      property booted_at : Time::Instant = Time.instant

      def initialize(@name : String, seed : Int32)
        @random = Random.new(seed.to_u64)
      end

      def fetch(name : String) : FakeDomain
        @mutex.synchronize { @domains[name]? } || raise NotFound.new("no VM named #{name} on #{@name}")
      end

      def require_agent(name : String) : FakeDomain
        domain = fetch(name)
        raise AgentUnavailable.new("the guest agent on #{name} isn't answering") unless domain.up?
        domain
      end

      def new_uuid : String
        UUID.random(@random).to_s
      end

      def random_mac : String
        "52:54:00:%02x:%02x:%02x" % {@random.rand(256), @random.rand(256), @random.rand(256)}
      end

      def boot_banner(name : String) : String
        "[    0.000000] Booting Linux on physical CPU 0x0000000000 [0x413fd0c1]\r\n[    4.218777] systemd[1]: Hostname set to <#{name}>.\r\n[    9.901233] cloud-init[702]: Cloud-init v. 24.1.3 running 'modules:final'\r\n[   10.402118] hotdish-fake login: \r\n"
      end

      def fake_data_disk_bytes(name : String) : Int64
        @data_disks[name]?.try(&.values.sum(0_i64) { |disk| disk.size_gb * 1024_i64 * 1024 * 1024 }) || 0_i64
      end
    end
  end
end
