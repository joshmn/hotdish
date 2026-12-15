require "../../../src/hotdish/fake_host"

module PrivateNetworkSpec
  class StubHost < Hotdish::FakeHost
    getter networks = Set(String).new
    getter nics = [] of {String, String, String}
    getter detached = [] of {String, String}
    getter files = {} of String => {String, Int32}
    getter commands = [] of Array(String)
    property running = Set(String).new
    getter stopped = Set(String).new
    property agent_up = true
    property netplan_exit = 0
    property netplan_stderr = ""
    property ensure_error : String? = nil
    property detach_error : String? = nil

    def initialize(id : Int64 = 1_i64, name : String = "pv1")
      super(id, name)
    end

    def domain(name : String) : Hotdish::HostTypes::DomainInfo?
      return unless @running.includes?(name) || @stopped.includes?(name)
      state = @running.includes?(name) ? Hotdish::HostTypes::DomainState::Running : Hotdish::HostTypes::DomainState::ShutOff
      Hotdish::HostTypes::DomainInfo.new(name, "uuid-#{name}", state, 2, 2_097_152_i64, 2_097_152_i64, true, true, @nics.select { |nic| nic[0] == name }.map(&.[2]))
    end

    def list_domains : Array(Hotdish::HostTypes::DomainInfo)
      (@running.to_a + @stopped.to_a).compact_map { |name| domain(name) }
    end

    def add_vm(name : String, running : Bool = true) : Nil
      running ? @running.add(name) : @stopped.add(name)
    end

    def stop_vm(name : String) : Nil
      @running.delete(name)
      @stopped.add(name)
    end

    def agent_ping(name : String) : Bool
      @agent_up && @running.includes?(name)
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
      @files["#{name}:#{path}"] = {content, mode}
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : Hotdish::HostTypes::ExecResult
      @commands << [name] + argv
      if argv == ["netplan", "apply"]
        return Hotdish::HostTypes::ExecResult.new(@netplan_exit, "", @netplan_stderr)
      end
      if argv.first == "rm"
        @files.delete("#{name}:#{argv.last}")
      end
      Hotdish::HostTypes::ExecResult.new(0, "", "")
    end

    def ensure_private_network(key : String) : Nil
      if message = @ensure_error
        raise Hotdish::Host::Error.new(message)
      end
      @networks.add(key)
    end

    def remove_private_network(key : String) : Nil
      @networks.delete(key)
    end

    def attach_private_nic(name : String, key : String, mac : String) : Nil
      raise Hotdish::Host::Error.new("#{key} isn't running on #{@name}") unless @networks.includes?(key)
      @nics << {name, key, mac}
    end

    def detach_private_nic(name : String, mac : String) : Nil
      if message = @detach_error
        raise Hotdish::Host::Error.new(message)
      end
      @detached << {name, mac}
      @nics.reject! { |nic| nic[0] == name && nic[2] == mac }
    end

    def nic_count(name : String) : Int32
      @nics.count { |nic| nic[0] == name }
    end
  end

  def self.wait_idle : Nil
    Hotdish::Jobs.wait_for_idle(10.seconds).should be_true
  end

  def self.setup(second_host : Bool = false) : StubHost
    Hotdish::Hosts.clear
    host = StubHost.new(1_i64, "pv1")
    Hotdish::Hosts.register(host)
    if second_host
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
      Hotdish::Hosts.register(StubHost.new(2_i64, "pv2"))
    end
    Hotdish.db.writer.exec("UPDATE hosts SET name = 'pv1' WHERE id = 1")
    host
  end

  def self.vm(name : String, host_id : Int64 = 1_i64, status : String = "ready", image : String = "ubuntu-24.04") : Hotdish::VMs::VM
    image_id = Hotdish.db.reader.query_one("SELECT id FROM images WHERE name = ?", image, as: Int64)
    mac = "52:54:00:#{Random::Secure.random_bytes(3).map { |byte| byte.to_s(16).rjust(2, '0') }.join(":")}"
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (?, ?, ?, ?, 2, 4096, 40, ?)", host_id, name, mac, image_id, status)
    Hotdish::VMs::Repo.find_by_name!(name)
  end

  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("admin")
  end
end
