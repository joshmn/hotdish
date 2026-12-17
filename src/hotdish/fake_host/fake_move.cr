require "digest/sha256"
require "./fake_host"
require "../guest_net/keyfile"
require "../os_profiles"

module Hotdish
  class FakeHost < Host
    GIB_BYTES = 1024_i64 * 1024 * 1024

    record MovePayload, bytes : Int64, sha256 : String, domain : FakeDomain?, files : Array(HostTypes::MoveFileTransfer) = [] of HostTypes::MoveFileTransfer, data_disks : Hash(String, FakeDataDisk) = {} of String => FakeDataDisk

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
    property move_corrupt : String? = nil
    property unsupported : Set(String) = Set(String).new
    @staged = {} of String => FakeDomain
    @staged_disks = {} of String => Hash(String, FakeDataDisk)
    getter discarded = [] of {String, Bool}
    getter discarded_files = [] of String
    getter sent_files = [] of Array(String)

    def supports?(feature : String) : Bool
      !unsupported.includes?(feature)
    end

    def self.move_lane(token : String) : MoveLane
      @@move_lock.synchronize { @@move_lanes[token] ||= MoveLane.new }
    end

    def self.drop_move_lane(token : String) : Nil
      @@move_lock.synchronize { @@move_lanes.delete(token) }
    end

    def staged?(name : String) : Bool
      @fake.mutex.synchronize { @staged.has_key?(name) }
    end

    def move_info : HostTypes::MoveInfo
      raise Error.new(move_too_old) unless move_ready
      HostTypes::MoveInfo.new("100.64.0.#{id % 250 + 1}", ["203.0.113.#{id % 250 + 1}"], 900_i64 * GIB_BYTES)
    end

    def move_source(name : String) : HostTypes::MoveSource
      raise Error.new(move_too_old) unless move_ready
      domain = fetch(name)
      files = fake_files(domain)
      snapshots = @fake.mutex.synchronize { domain.snapshots.map { |info| HostTypes::MoveSnapshot.new(info.name, "<domainsnapshot><name>#{info.name}</name><creationTime>#{info.created_at}</creationTime></domainsnapshot>") } }
      main = files.select { |file| file.drive == "vda" }.last
      HostTypes::MoveSource.new(fake_xml(domain), main.path, "qcow2", main.bytes, domain.disk_gb * GIB_BYTES, nil, files, snapshots)
    end

    def fake_files(domain : FakeDomain) : Array(HostTypes::MoveFile)
      snapshots = @fake.mutex.synchronize { domain.snapshots.map(&.name) }
      drives = [{"vda", "#{domain.name}.qcow2", fake_bytes(domain), domain.disk_gb * GIB_BYTES}]
      data_disks(domain.name).to_a.sort_by { |(_, disk)| disk.target }.each do |disk_name, disk|
        drives << {disk.target, "#{domain.name}_#{disk_name}.qcow2", {disk.size_gb * GIB_BYTES // 16, 1024_i64 * 1024}.max, disk.size_gb * GIB_BYTES}
      end
      files = [] of HostTypes::MoveFile
      drives.each do |drive, base, bytes, virtual|
        names = [base] + snapshots.map { |snapshot| "#{base}.#{snapshot}" }
        names.each_with_index do |file, index|
          size = index == 0 ? bytes : 4_i64 * 1024 * 1024 * (index + 1)
          files << HostTypes::MoveFile.new(file, "/var/lib/hotdish/host/disks/#{file}", size, virtual, "qcow2", drive, index > 0 ? names[index - 1] : nil, index == names.size - 1)
        end
      end
      files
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
        if !request.probe? && request.files.empty? && payload.bytes != request.expected_bytes
          raise Error.new("the copy of #{request.vm_name}'s disk is #{payload.bytes} bytes, expected #{request.expected_bytes}")
        end
        request.files.each_with_index do |file, index|
          arrived = payload.files[index]?
          unless arrived && arrived.name == file.name && arrived.bytes == file.bytes
            raise Error.new("the copy of #{file.name} is #{arrived.try(&.bytes) || 0} bytes, expected #{file.bytes}")
          end
        end
        results = payload.files.map do |file|
          file.name == move_corrupt ? file.copy_with(sha256: Digest::SHA256.hexdigest("corrupt #{file.name}")) : file
        end
        if copied = payload.domain
          @fake.mutex.synchronize do
            @staged[request.vm_name] = copied
            @staged_disks[request.vm_name] = payload.data_disks
          end
          results.each { |file| reporter.log("received #{file.bytes} bytes of #{file.name}, sha256 #{file.sha256}") }
          reporter.log("received #{payload.bytes} bytes, sha256 #{payload.sha256}") if results.empty?
        end
        lane.ack.send(nil)
        HostTypes::MoveTransfer.new("fake", payload.bytes, results.first?.try(&.sha256) || payload.sha256, (Time.instant - started).total_seconds, request.files.empty? ? [] of HostTypes::MoveFileTransfer : results)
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
      disks = {} of String => FakeDataDisk
      files = [] of HostTypes::MoveFileTransfer
      bytes = if request.probe?
                move_rate * request.probe_seconds.clamp(1, 30)
              else
                domain = fetch(request.vm_name)
                raise Error.new("#{request.vm_name} is still running on #{@name}, it has to be off before its disk can be copied") unless domain.state.shut_off?
                copied = copy_domain(domain)
                disks = data_disks(request.vm_name)
                unless request.files.empty?
                  known = fake_files(domain).map(&.name)
                  request.files.each do |file|
                    raise Error.new("#{file.path} isn't one of #{request.vm_name}'s disk files, refusing to send it") unless known.includes?(file.name)
                  end
                  @fake.mutex.synchronize { @sent_files << request.files.map(&.name) }
                  files = request.files.map { |file| HostTypes::MoveFileTransfer.new(file.name, file.bytes, Digest::SHA256.hexdigest("#{file.name}:#{file.bytes}")) }
                end
                files.empty? ? fake_bytes(domain) : files.sum(0_i64, &.bytes)
              end
      sha256 = files.first?.try(&.sha256) || Digest::SHA256.hexdigest("#{request.vm_name}:#{bytes}")
      unless request.probe?
        4.times do |step|
          nap(0.1)
          reporter.progress("copying the disk", bytes_done: bytes * (step + 1) // 4, bytes_total: bytes, rate: move_rate)
          reporter.check_cancelled!
        end
      end
      lane = FakeHost.move_lane(request.token)
      lane.data.send(MovePayload.new(bytes, sha256, copied, files, disks))
      select
      when lane.ack.receive
      when timeout(request.connect_seconds.seconds)
        FakeHost.drop_move_lane(request.token)
        raise Error.new("couldn't reach the other host at #{address}:#{request.port} (it never answered)")
      end
      elapsed = (Time.instant - started).total_seconds
      seconds = request.probe? ? bytes / move_rate.to_f : {elapsed, 0.001}.max
      HostTypes::MoveTransfer.new(address, bytes, sha256, seconds, files)
    end

    def move_place(request : HostTypes::MovePlace) : String
      raise Error.new(move_too_old) unless move_ready
      fail_move!("place")
      name = request.vm_name
      raise Error.new("#{@name} already has a VM named #{name}") if domain(name)
      staged = @fake.mutex.synchronize { @staged.delete(name) } || raise Error.new("the copy of #{name}'s disk isn't on #{@name}, so there is nothing to set up")
      staged_disks = @fake.mutex.synchronize { @staged_disks.delete(name) } || {} of String => FakeDataDisk
      unless request.files.empty?
        drives = request.files.map(&.drive).uniq
        wanted = staged_disks.values.map(&.target)
        raise Error.new("the disks in #{name}'s definition don't match the files that were copied") unless (drives - ["vda"]).sort == wanted.sort
      end
      network = request.network
      placed = FakeDomain.new(name, request.uuid || new_uuid, HostTypes::DomainState::ShutOff, request.vcpus, request.ram_mb, staged.disk_gb, network.mac.downcase, network.address, staged.base_load)
      placed.tailscale_ip = staged.tailscale_ip
      case request.guest_network
      when OsProfiles::NETWORK_MANAGER then placed.files[GuestNet::Keyfile.main_path] = {request.netplan, 0o600}
      when OsProfiles::NETPLAN         then placed.files[LocalHost::MOVE_NETPLAN_PATH] = {request.netplan, 0o600}
      end
      placed.filter_addresses = network.uses_ipv6? ? [] of String : [network.address]
      request.snapshots.each do |snapshot|
        created = snapshot.xml.match(/<creationTime>(\d+)<\/creationTime>/).try(&.[1].to_i64) || 0_i64
        placed.snapshots << HostTypes::SnapshotInfo.new(snapshot.name, "", created, "shutoff", 0_i64)
      end
      @fake.mutex.synchronize do
        @fake.data_disks[name] = staged_disks.transform_values(&.copy_with(live: false)) unless staged_disks.empty?
        @fake.domains[name] = placed
        @bridges[name] = network.bridge
      end
      placed.uuid
    end

    def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
      raise Error.new(move_too_old) unless move_ready
      fail_move!("discard")
      @fake.mutex.synchronize do
        @discarded << {name, domain}
        files.try { |list| @discarded_files.concat(list) }
        @staged.delete(name)
        @staged_disks.delete(name)
        if domain
          @fake.domains.delete(name)
          @fake.data_disks.delete(name)
        end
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
