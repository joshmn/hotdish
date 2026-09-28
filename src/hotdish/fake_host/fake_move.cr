require "digest/sha256"
require "./fake_host"
require "../guest_net/keyfile"
require "../os_profiles"

module Hotdish
  class FakeHost < Host
    GIB_BYTES = 1024_i64 * 1024 * 1024

    record MovePayload, bytes : Int64, sha256 : String, domain : FakeDomain?

    class MoveLane
      getter data = Channel(MovePayload).new(1)
      getter ack = Channel(Nil).new(1)
    end

    @@move_lanes = {} of String => MoveLane
    @@move_lock = Mutex.new

    property move_failure : String? = nil
    property move_failure_message : String = "the fake host was set to fail this step"
    property? move_reachable : Bool = true
    property move_ready : Bool = true
    property move_rate : Int64 = 400_i64 * 1024 * 1024
    @staged = {} of String => FakeDomain
    getter discarded = [] of {String, Bool}

    def self.move_lane(token : String) : MoveLane
      @@move_lock.synchronize { @@move_lanes[token] ||= MoveLane.new }
    end

    def self.drop_move_lane(token : String) : Nil
      @@move_lock.synchronize { @@move_lanes.delete(token) }
    end

    def staged?(name : String) : Bool
      @mutex.synchronize { @staged.has_key?(name) }
    end

    def move_info : HostTypes::MoveInfo
      raise Error.new(move_too_old) unless move_ready
      HostTypes::MoveInfo.new("100.64.0.#{id % 250 + 1}", ["203.0.113.#{id % 250 + 1}"], 900_i64 * GIB_BYTES)
    end

    def move_source(name : String) : HostTypes::MoveSource
      raise Error.new(move_too_old) unless move_ready
      domain = fetch(name)
      HostTypes::MoveSource.new(fake_xml(domain), "/var/lib/hotdish/host/disks/#{name}.qcow2", "qcow2", fake_bytes(domain), domain.disk_gb * GIB_BYTES)
    end

    def move_receive(request : HostTypes::MoveReceive, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      raise Error.new(move_too_old) unless move_ready
      fail_move!("receive")
      unless request.probe?
        raise Error.new("#{@name} already has a VM named #{request.vm_name}") if domain(request.vm_name)
      end
      lane = FakeHost.move_lane(request.token)
      started = Time.instant
      begin
        payload = select
        when value = lane.data.receive
          value
        when timeout(request.wait_seconds.seconds)
          raise Error.new("the other host didn't connect within #{request.wait_seconds} seconds")
        end
        if !request.probe? && payload.bytes != request.expected_bytes
          raise Error.new("the copy of #{request.vm_name}'s disk is #{payload.bytes} bytes, expected #{request.expected_bytes}")
        end
        if copied = payload.domain
          @mutex.synchronize { @staged[request.vm_name] = copied }
          reporter.log("received #{payload.bytes} bytes, sha256 #{payload.sha256}")
        end
        lane.ack.send(nil)
        HostTypes::MoveTransfer.new("fake", payload.bytes, payload.sha256, (Time.instant - started).total_seconds)
      ensure
        FakeHost.drop_move_lane(request.token)
      end
    end

    def move_send(request : HostTypes::MoveSend, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
      raise Error.new(move_too_old) unless move_ready
      fail_move!("send")
      address = request.addresses.first? || raise Error.new("the panel didn't say where the other host is")
      unless move_reachable?
        raise Error.new("couldn't reach the other host at #{request.addresses.map { |entry| "#{entry}:#{request.port}" }.join(" or ")}")
      end
      started = Time.instant
      copied = nil
      bytes = if request.probe?
                move_rate * request.probe_seconds.clamp(1, 30)
              else
                domain = fetch(request.vm_name)
                raise Error.new("#{request.vm_name} is still running on #{@name}, it has to be off before its disk can be copied") unless domain.state.shut_off?
                copied = copy_domain(domain)
                fake_bytes(domain)
              end
      sha256 = Digest::SHA256.hexdigest("#{request.vm_name}:#{bytes}")
      unless request.probe?
        4.times do |step|
          nap(0.1)
          reporter.progress("copying the disk", bytes_done: bytes * (step + 1) // 4, bytes_total: bytes, rate: move_rate)
          reporter.check_cancelled!
        end
      end
      lane = FakeHost.move_lane(request.token)
      lane.data.send(MovePayload.new(bytes, sha256, copied))
      select
      when lane.ack.receive
      when timeout(request.connect_seconds.seconds)
        FakeHost.drop_move_lane(request.token)
        raise Error.new("couldn't reach the other host at #{address}:#{request.port} (it never answered)")
      end
      elapsed = (Time.instant - started).total_seconds
      seconds = request.probe? ? bytes / move_rate.to_f : {elapsed, 0.001}.max
      HostTypes::MoveTransfer.new(address, bytes, sha256, seconds)
    end

    def move_place(request : HostTypes::MovePlace) : String
      raise Error.new(move_too_old) unless move_ready
      fail_move!("place")
      name = request.vm_name
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      staged = @mutex.synchronize { @staged.delete(name) } || raise Error.new("the copy of #{name}'s disk isn't on #{@name}, so there is nothing to set up")
      network = request.network
      placed = FakeDomain.new(name, request.uuid || new_uuid, HostTypes::DomainState::ShutOff, request.vcpus, request.ram_mb, staged.disk_gb, network.mac.downcase, network.address, staged.base_load)
      placed.tailscale_ip = staged.tailscale_ip
      case request.guest_network
      when OsProfiles::NETWORK_MANAGER then placed.files[GuestNet::Keyfile.main_path] = {request.netplan, 0o600}
      when OsProfiles::NETPLAN         then placed.files[LocalHost::MOVE_NETPLAN_PATH] = {request.netplan, 0o600}
      end
      placed.filter_addresses = network.uses_ipv6? ? [] of String : [network.address]
      @mutex.synchronize do
        @domains[name] = placed
        @bridges[name] = network.bridge
      end
      placed.uuid
    end

    def move_discard(name : String, domain : Bool) : Nil
      raise Error.new(move_too_old) unless move_ready
      fail_move!("discard")
      @mutex.synchronize do
        @discarded << {name, domain}
        @staged.delete(name)
        @domains.delete(name) if domain
      end
    end

    private def fail_move!(step : String) : Nil
      raise Error.new(move_failure_message) if move_failure == step
    end

    private def fake_bytes(domain : FakeDomain) : Int64
      {domain.disk_gb * GIB_BYTES // 8, GIB_BYTES}.max
    end

    private def copy_domain(domain : FakeDomain) : FakeDomain
      copy = FakeDomain.new(domain.name, domain.uuid, HostTypes::DomainState::ShutOff, domain.vcpus, domain.ram_mb, domain.disk_gb, domain.mac, domain.address, domain.base_load)
      copy.tailscale_ip = domain.tailscale_ip
      copy
    end

    private def fake_xml(domain : FakeDomain) : String
      <<-XML
        <domain type="kvm">
          <name>#{domain.name}</name>
          <uuid>#{domain.uuid}</uuid>
          <memory unit="MiB">#{domain.ram_mb}</memory>
          <vcpu>#{domain.vcpus}</vcpu>
          <os><type arch="x86_64" machine="q35">hvm</type></os>
          <devices>
            <disk type="file" device="disk"><driver name="qemu" type="qcow2"/><source file="/var/lib/hotdish/host/disks/#{domain.name}.qcow2"/><target dev="vda" bus="virtio"/></disk>
            <interface type="bridge"><mac address="#{domain.mac}"/><source bridge="br0"/><model type="virtio"/></interface>
          </devices>
        </domain>
        XML
    end
  end
end
