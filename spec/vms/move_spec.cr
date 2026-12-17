require "./support/all"
require "base64"
require "../../src/hotdish/fake_host"

module MoveSpec
  class QuietFake < Hotdish::FakeHost
    def guest_interfaces(name : String) : Array(Hotdish::HostTypes::GuestInterface)
      [] of Hotdish::HostTypes::GuestInterface
    end
  end

  class StubbornFake < Hotdish::FakeHost
    def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
      return if action.shutdown?
      super
    end
  end

  class EditedMidMove < Hotdish::FakeHost
    property edit : Proc(Nil)? = nil

    def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(Hotdish::HostTypes::FirewallRule)?) : Nil
      super
      edit.try(&.call)
      @edit = nil
    end
  end

  def self.pem(text : String) : String
    "-----BEGIN CERTIFICATE-----\n#{Base64.strict_encode(text)}\n-----END CERTIFICATE-----\n"
  end

  def self.setup(source : Hotdish::FakeHost = Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), target : Hotdish::FakeHost = Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2)) : {Hotdish::FakeHost, Hotdish::FakeHost}
    VMSpec.setup
    Hotdish::Hosts.clear
    Hotdish::Hosts.register(source)
    Hotdish::Hosts.register(target)
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, address) VALUES (2, 'rack', 'remote', 'online', '198.51.100.20')")
    VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
    VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
    Hotdish::VMs::Move.issue_keys = -> { Hotdish::VMs::Move::Credentials.new(pem("ca"), pem("server"), "server key", pem("client"), "client key") }
    Hotdish::VMs::Move.poll_interval = 5.milliseconds
    Hotdish::VMs::Move.boot_timeout = 300.milliseconds
    Hotdish::VMs::Move.address_timeout = 200.milliseconds
    Hotdish::VMs::Move.wait_seconds = 2
    Hotdish::VMs::Move.connect_seconds = 2
    Hotdish::VMs::Move.probe_seconds = 1
    Hotdish::VMs::Move.receive_grace = 2.seconds
    {source, target}
  end

  def self.vm(name : String = "app1", protect : Bool = false, firewall_ids : Array(Int64) = [] of Int64) : Hotdish::VMs::VM
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params(name, host_id: 1_i64, protect: protect, firewall_ids: firewall_ids), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish::VMs::Repo.find!(vm.id)
  end

  SNAPSHOT = "hd-20261201T000000Z"

  def self.with_layers(name : String = "app1") : Hotdish::VMs::VM
    vm = self.vm(name)
    Hotdish::VMs::Disks.add(vm, "data", 10_i64, VMSpec.actor)
    Hotdish::VMs::Disks.add(Hotdish::VMs::Repo.find!(vm.id), "logs", 5_i64, VMSpec.actor)
    VMSpec.wait_idle
    host = Hotdish::Hosts.get(vm.host_id)
    host.create_snapshot(vm.name, SNAPSHOT, "before")
    Hotdish.db.writer.exec("INSERT INTO snapshot_autos (vm_id, snapshot) VALUES (?, ?)", vm.id, SNAPSHOT)
    Hotdish::VMs::Repo.find!(vm.id)
  end

  def self.job(job_id : Int64) : Hotdish::Jobs::Job
    VMSpec.wait_idle
    Hotdish::Jobs.find(job_id).not_nil!
  end

  def self.audit(action : String) : Array({String, String})
    Hotdish.db.reader.query_all("SELECT result, details FROM audit_log WHERE action = ? ORDER BY id", action, as: {String, String})
  end
end

describe Hotdish::VMs::Move do
  after_each do
    Hotdish::VMs::Move.hosts_changed = ->(_host_id : Int64) { }
  end

  describe ".destinations" do
    it "lists the other servers and says in plain words why one can't take the vm" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status, accepts_new_vms) VALUES (3, 'closed', 'remote', 'online', 0)")
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (4, 'gone', 'remote', 'offline')")
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (5, 'old', 'remote', 'online')")
      closed = Hotdish::FakeHost.new(3_i64, "closed", 0.0, 3)
      old = Hotdish::FakeHost.new(5_i64, "old", 0.0, 5)
      old.move_ready = false
      Hotdish::Hosts.register(closed)
      Hotdish::Hosts.register(old)
      VMSpec.seed_pool(5_i64, "10.0.5.0/28", "10.0.5.1")
      found = Hotdish::VMs::Move.destinations(vm).to_h { |entry| {entry.name, entry} }
      found.keys.sort.should eq(["closed", "gone", "old", "rack"])
      found["rack"].usable.should be_true
      found["rack"].free_addresses.should eq(13)
      found["closed"].reason.to_s.should contain("isn't taking new VMs")
      found["gone"].reason.to_s.should contain("isn't connected")
      found["old"].reason.to_s.should contain("update old to #{Hotdish::HostTypes::MOVE_AGENT_VERSION} or newer")
      source.online?.should be_true
      target.online?.should be_true
    end

    it "refuses a server with another cpu architecture or no free addresses" do
      _, target = MoveSpec.setup
      vm = MoveSpec.vm
      target.arch = "arm64" == Hotdish::Host::COMPILED_ARCH ? "amd64" : "arm64"
      reason = Hotdish::VMs::Move.destinations(vm).first.reason.to_s
      reason.should contain("runs #{target.arch}")
      target.arch = Hotdish::Host::COMPILED_ARCH
      Hotdish.db.writer.exec("UPDATE ips SET state = 'excluded' WHERE subnet_id IN (SELECT id FROM subnets WHERE host_id = 2)")
      Hotdish::VMs::Move.destinations(vm).first.reason.to_s.should contain("no free addresses")
    end
  end

  describe ".check" do
    it "measures the link and explains what changes" do
      MoveSpec.setup
      vm = MoveSpec.vm
      plan = Hotdish::VMs::Move.check(vm, 2_i64)
      plan.problems.should be_empty
      plan.address.should eq("10.0.1.2")
      plan.old_address.should eq("10.0.0.2")
      plan.tailscale_ip.should_not be_nil
      plan.measured.should be_true
      plan.via.should eq("Tailscale")
      plan.links.first.should eq("100.64.0.3")
      plan.links.should contain("198.51.100.20")
      plan.running.should be_true
      plan.downtime_seconds.should be > 0
      plan.target_name.should eq("rack")
    end

    it "uses the public address when the servers can't both use Tailscale" do
      _, target = MoveSpec.setup(Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), NoTailscaleFake.new(2_i64, "rack", 0.0, 2))
      vm = MoveSpec.vm
      plan = Hotdish::VMs::Move.check(vm, 2_i64)
      plan.problems.should be_empty
      plan.links.first.should eq("198.51.100.20")
      plan.via.should eq("rack's address 198.51.100.20")
      target.name.should eq("rack")
    end

    it "lists the extra addresses that change and blocks a server it can't reach" do
      source, _ = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address = '10.0.0.9'", vm.id)
      source.move_reachable = false
      plan = Hotdish::VMs::Move.check(vm, 2_i64)
      plan.old_extras.should eq(["10.0.0.9"])
      plan.problems.size.should eq(1)
      plan.problems.first.should contain("local can't reach rack")
      plan.problems.first.should contain("TCP port 8042")
    end

    it "blocks a server without enough free addresses for the extra ones" do
      MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address = '10.0.0.9'", vm.id)
      Hotdish.db.writer.exec("UPDATE ips SET state = 'excluded' WHERE address LIKE '10.0.1.%' AND address != '10.0.1.2'")
      plan = Hotdish::VMs::Move.check(vm, 2_i64)
      plan.ready?.should be_false
      plan.problems.any?(&.includes?("rack has 1 free address in its IP pool and app1 needs 2")).should be_true
      Hotdish::VMs::Move.destinations(vm).find { |entry| entry.name == "rack" }.not_nil!.usable.should be_false
    end

    it "plans every disk and snapshot and counts them in the copy and the space check" do
      source, _ = MoveSpec.setup
      vm = MoveSpec.with_layers
      plan = Hotdish::VMs::Move.check(vm, 2_i64)
      plan.problems.should be_empty
      plan.disks.map { |disk| {disk.name, disk.target, disk.files} }.should eq([{"main", "vda", 2}, {"data", "vdb", 2}, {"logs", "vdc", 2}])
      plan.snapshots.should eq([MoveSpec::SNAPSHOT])
      files = source.move_source(vm.name).files
      files.size.should eq(6)
      plan.disk_bytes.should eq(files.sum(0_i64, &.bytes))
      plan.disks.sum(0_i64, &.bytes).should eq(plan.disk_bytes)
      plan.virtual_bytes.should eq((20_i64 + 10 + 5) * 1024 * 1024 * 1024)
    end

    it "says which disks don't line up when Hot Dish and the server disagree" do
      MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, 'data', 'vdb', 10)", vm.id)
      plan = Hotdish::VMs::Move.check(vm, 2_i64, probe: false)
      plan.problems.should contain("app1's extra disks in Hot Dish (data) don't match the disks on its host (none). Check its Extra disks list first")
    end

    it "asks to update an agent that can't copy extra disks or snapshots" do
      source, target = MoveSpec.setup
      vm = MoveSpec.with_layers
      target.unsupported = Set{Hotdish::HostTypes::MOVE_DISKS_FEATURE}
      plan = Hotdish::VMs::Move.check(vm, 2_i64, probe: false)
      plan.problems.should contain("Update rack first, its agent is too old to move a VM with extra disks or snapshots. app1 has extra disks (data, logs) and 1 snapshot")
      Hotdish::VMs::Move.destinations(vm).first.reason.should eq("Update rack first, its agent is too old to move a VM with extra disks or snapshots. app1 has extra disks")
      target.unsupported = Set(String).new
      source.unsupported = Set{Hotdish::HostTypes::MOVE_DISKS_FEATURE}
      Hotdish::VMs::Move.check(vm, 2_i64, probe: false).problems.should contain("Update local first, its agent is too old to move a VM with extra disks or snapshots. app1 has extra disks (data, logs) and 1 snapshot")
      expect_raises(Hotdish::VMs::Error, /Update local first/) { Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor) }
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vm_moves", as: Int64).should eq(0)
    end

    it "still moves a plain vm through an agent that can't copy extra disks" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      source.unsupported = Set{Hotdish::HostTypes::MOVE_DISKS_FEATURE}
      target.unsupported = Set{Hotdish::HostTypes::MOVE_DISKS_FEATURE}
      Hotdish::VMs::Move.check(vm, 2_i64).problems.should be_empty
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
    end

    it "blocks a vm in rescue mode" do
      MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("INSERT INTO vm_rescues (vm_id, phase, password, was_running, started_by) VALUES (?, 'ready', 'x', 0, 'admin')", vm.id)
      plan = Hotdish::VMs::Move.check(vm, 2_i64, probe: false)
      plan.problems.should contain("#{vm.name} is in rescue mode. Leave rescue mode first, then move it")
    end

    it "says when the picked address isn't free" do
      MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish::VMs::Move.check(vm, 2_i64, "10.0.1.1", probe: false).problems.should contain("10.0.1.1 is already in use on rack")
      Hotdish::VMs::Move.check(vm, 2_i64, "10.9.9.9", probe: false).problems.should contain("10.9.9.9 isn't in rack's IP pool")
      expect_raises(Hotdish::VMs::ValidationError, /already on local/) { Hotdish::VMs::Move.check(vm, 1_i64) }
    end
  end

  describe ".start" do
    it "writes a NetworkManager profile into an AlmaLinux VM's disk instead of netplan" do
      _, target = MoveSpec.setup
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("app1", host_id: 1_i64, protect: false, os: "almalinux-9"), VMSpec.actor)
      VMSpec.wait_idle
      job = MoveSpec.job(Hotdish::VMs::Move.start(Hotdish::VMs::Repo.find!(vm.id), 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      target.file("app1", "/etc/netplan/50-hotdish.yaml").should be_nil
      keyfile = target.file("app1", Hotdish::GuestNet::Keyfile.main_path).not_nil![0]
      keyfile.should contain("address1=10.0.1.2/28")
      keyfile.should contain("mac-address=#{vm.mac.upcase}")
    end

    it "moves the vm, switches the database over and removes the old copy" do
      source, target = MoveSpec.setup
      firewall = Hotdish::Firewalls::Service.create("movers", [Hotdish::Firewalls::RuleInput.new("tcp", "443", "any")], VMSpec.actor)
      vm = MoveSpec.vm(firewall_ids: [firewall.id])
      Hotdish.db.writer.exec("INSERT INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (1, 'vm:app1', 'cpu', 60, 1.0, 2.0)")
      network = Hotdish::PrivateNetworks::Repo.insert(1_i64, "back")
      Hotdish::PrivateNetworks::Repo.add_member(network.id, vm.id, "10.200.1.2", "52:54:00:aa:bb:cc")
      notified = [] of Int64
      Hotdish::VMs::Move.hosts_changed = ->(host_id : Int64) { notified << host_id; nil }
      tailscale = vm.tailscale_ip
      job_id = Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor)
      Hotdish::VMs::Moving.active?(vm.id).should be_true
      job = MoveSpec.job(job_id)
      job.status.should eq("succeeded"), job.log
      job.kind.should eq("vm.move")
      Hotdish::Jobs::Slots.hosts_for(job_id).should eq([1_i64, 2_i64])
      moved = Hotdish::VMs::Repo.find!(vm.id)
      moved.host_id.should eq(2)
      moved.ip_address.should eq("10.0.1.2")
      moved.tailscale_ip.should eq(tailscale)
      moved.status.should eq("ready")
      Hotdish::VMs::IpPool.addresses_for(vm.id).map(&.address).should eq(["10.0.1.2"])
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE address = '10.0.0.2'", as: String).should eq("free")
      source.domain("app1").should be_nil
      info = target.domain("app1").not_nil!
      info.state.should eq(Hotdish::HostTypes::DomainState::Running)
      info.macs.should eq([vm.mac])
      target.filter_addresses("app1").should eq(["10.0.1.2"])
      target.firewall_rules("app1").not_nil!.map(&.port_from).should eq([443])
      target.file("app1", "/etc/netplan/50-hotdish.yaml").not_nil![0].should contain("10.0.1.2/28")
      Hotdish::PrivateNetworks::Repo.memberships(vm.id).should be_empty
      Hotdish.db.reader.query_one("SELECT host_id FROM metrics_1m WHERE subject = 'vm:app1'", as: Int64).should eq(2)
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      Hotdish.db.reader.query_one("SELECT state FROM vm_moves WHERE vm_id = ?", vm.id, as: String).should eq("done")
      MoveSpec.audit("vm.move").map(&.[0]).should eq(["ok"])
      MoveSpec.audit("vm.moved").map(&.[0]).should eq(["ok"])
      notified.sort.should eq([1_i64, 2_i64])
      job.log.should contain("matches on both hosts")
    end

    it "applies firewall changes made while the move was copying on the new host" do
      target = MoveSpec::EditedMidMove.new(2_i64, "rack", 0.0, 2)
      _, target = MoveSpec.setup(target: target)
      firewall = Hotdish::Firewalls::Service.create("movers", [Hotdish::Firewalls::RuleInput.new("tcp", "443", "any")], VMSpec.actor)
      vm = MoveSpec.vm(firewall_ids: [firewall.id])
      target.as(MoveSpec::EditedMidMove).edit = -> { Hotdish.db.writer.exec("UPDATE firewall_rules SET port_from = 8443, port_to = 8443 WHERE firewall_id = ?", firewall.id); nil }
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      target.firewall_rules("app1").not_nil!.map(&.port_from).should eq([8443])
      Hotdish::Firewalls::Service.status(vm.id)[0].applied?.should be_true
    end

    it "takes the extra addresses along and frees the old ones" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address IN ('10.0.0.9', '10.0.0.10')", vm.id)
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      held = Hotdish::VMs::IpPool.addresses_for(vm.id)
      held.map(&.address).should eq(["10.0.1.2", "10.0.1.3", "10.0.1.4"])
      held.map(&.is_primary).should eq([true, false, false])
      held.map(&.state).uniq.should eq(["used"])
      Hotdish.db.reader.query_all("SELECT state FROM ips WHERE address IN ('10.0.0.2', '10.0.0.9', '10.0.0.10')", as: String).uniq.should eq(["free"])
      target.filter_addresses("app1").should eq(["10.0.1.2", "10.0.1.3", "10.0.1.4"])
      netplan = target.file("app1", "/etc/netplan/50-hotdish.yaml").not_nil![0]
      netplan.should contain("10.0.1.3/28")
      netplan.should contain("10.0.1.4/28")
      netplan.scan("to: default").size.should eq(1)
      job.log.should contain("10.0.1.2, 10.0.1.3 and 10.0.1.4")
      source.domain("app1").should be_nil
    end

    it "frees the reserved extra addresses when the move fails" do
      _, target = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address = '10.0.0.9'", vm.id)
      target.move_failure = "place"
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("failed")
      Hotdish::VMs::IpPool.addresses_for(vm.id).map(&.address).should eq(["10.0.0.2", "10.0.0.9"])
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE address LIKE '10.0.1.%' AND state != 'free' AND state != 'excluded'", as: Int64).should eq(0)
    end

    it "waits while the new server is full and puts everything back when cancelled" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish::Settings.set("jobs.heavy_per_host", "1")
      held = SpecSupport.hold_slots(2_i64)
      job_id = Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor)
      sleep 30.milliseconds
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("waiting")
      Hotdish::Jobs::Slots.place(job_id).not_nil!.host_id.should eq(2)
      Hotdish::Jobs.cancel(job_id).should be_true
      job = MoveSpec.job(job_id)
      job.status.should eq("cancelled"), job.log
      Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(1)
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      target.domain("app1").should be_nil
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE address = '10.0.1.2'", as: String).should eq("free")
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      SpecSupport.free_slots(held)
    end

    it "puts everything back when it's cancelled while another move goes into the same server" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      gate = Hotdish::VMs::Move::Gate.for(2_i64)
      gate.acquire(Hotdish::Jobs::MemoryReporter.new, "rack")
      begin
        job_id = Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor)
        sleep 30.milliseconds
        Hotdish::Jobs.cancel(job_id).should be_true
        job = MoveSpec.job(job_id)
        job.status.should eq("cancelled"), job.log
      ensure
        gate.release
      end
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE address = '10.0.1.2'", as: String).should eq("free")
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      target.domain("app1").should be_nil
    end

    it "still finishes when a step after the switch breaks" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish::VMs::Move.hosts_changed = ->(_host_id : Int64) { raise "boom" }
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      job.log.should contain("boom")
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(2)
      source.domain("app1").should be_nil
      target.domain("app1").should_not be_nil
    end

    it "keeps a queued move's vm locked after a panel restart" do
      MoveSpec.setup
      vm = MoveSpec.vm
      held = SpecSupport.hold_slots(2_i64)
      address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
      params = {"address_id" => address.id.to_s, "links" => "198.51.100.20"}.to_json
      job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, params) VALUES (1, ?, 'app1', 'vm.move', 'waiting', 'josh', ?)", vm.id, params).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, 2)", job_id)
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id) VALUES (?, 'app1', ?, 1, 2, ?)", vm.id, job_id, address.id)
      Hotdish::VMs::Move.install_waiting
      Hotdish::Jobs::Slots.resume_on_boot.should eq(1)
      expect_raises(Hotdish::VMs::BusyError) { Hotdish::VMs::Service.update_notes(vm, "hi", VMSpec.actor) }
      Hotdish::Jobs.cancel(job_id).should be_true
      MoveSpec.job(job_id).status.should eq("cancelled")
      Hotdish::VMs::Locks.busy?(1_i64, "app1").should be_false
      Hotdish::VMs::Moving.active?(vm.id).should be_false
    ensure
      SpecSupport.free_slots(held) if held
      Hotdish::Jobs::Slots.unregister("vm.move")
    end

    it "keeps a stopped vm stopped" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      source.power(vm.name, Hotdish::HostTypes::PowerAction::ForceOff)
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      target.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      job.log.should contain("stays off")
    end

    it "puts the vm back on its old server when setting it up on the new one fails" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      target.move_failure = "place"
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("failed")
      current = Hotdish::VMs::Repo.find!(vm.id)
      current.host_id.should eq(1)
      current.ip_address.should eq("10.0.0.2")
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      target.domain("app1").should be_nil
      target.staged?("app1").should be_false
      target.discarded.should eq([{"app1", true}])
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE address = '10.0.1.2'", as: String).should eq("free")
      Hotdish.db.reader.query_one("SELECT state FROM vm_moves WHERE vm_id = ?", vm.id, as: String).should eq("failed")
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      MoveSpec.audit("vm.moved").map(&.[0]).should eq(["failed"])
      job.log.should contain("started app1 again on local")
    end

    it "removes the new copy and starts the old one when the vm doesn't come up" do
      source, target = MoveSpec.setup(Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), MoveSpec::QuietFake.new(2_i64, "rack", 0.0, 2))
      vm = MoveSpec.vm
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("failed")
      job.error.to_s.should contain("didn't show 10.0.1.2")
      target.domain("app1").should be_nil
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(1)
    end

    it "leaves the vm off when the new copy started and can't be stopped" do
      source, target = MoveSpec.setup(Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), MoveSpec::QuietFake.new(2_i64, "rack", 0.0, 2))
      vm = MoveSpec.vm
      target.move_failure = "discard"
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("failed")
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
      job.log.should contain("left off on local to keep two copies from running")
    end

    it "stops without cutting the power unless you allowed it" do
      source, _ = MoveSpec.setup(MoveSpec::StubbornFake.new(1_i64, "local", 0.0, 1), Hotdish::FakeHost.new(2_i64, "rack", 0.0, 2))
      vm = MoveSpec.vm
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
      job.status.should eq("failed")
      job.error.to_s.should contain("didn't shut down")
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, true, "app1", VMSpec.actor))
      job.status.should eq("succeeded"), job.log
      job.log.should contain("cutting the power as you allowed")
    end

    it "refuses a wrong name, forcing off a protected vm and a vm that can't move" do
      source, _ = MoveSpec.setup
      vm = MoveSpec.vm(protect: true)
      expect_raises(Hotdish::VMs::ValidationError, /type app1/) { Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "nope", VMSpec.actor) }
      expect_raises(Hotdish::VMs::ProtectedError) { Hotdish::VMs::Move.start(vm, 2_i64, nil, true, "app1", VMSpec.actor) }
      Hotdish.db.writer.exec("UPDATE ips SET state = 'used', vm_id = ?, is_primary = 0 WHERE address = '10.0.0.9'", vm.id)
      Hotdish.db.writer.exec("UPDATE ips SET state = 'excluded' WHERE address LIKE '10.0.1.%' AND address != '10.0.1.2'")
      expect_raises(Hotdish::VMs::Error, /app1 needs 2/) { Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor) }
      MoveSpec.audit("vm.move").map(&.[0]).should eq(["failed", "failed", "failed"])
      source.name.should eq("local")
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vm_moves", as: Int64).should eq(0)
    end

    it "keeps other actions off the vm while it moves" do
      MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish::VMs::Locks.claim(1_i64, vm.name)
      expect_raises(Hotdish::VMs::BusyError) { Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor) }
      Hotdish::VMs::Locks.release(1_i64, vm.name)
    end
  end

  describe ".settle_interrupted" do
    it "puts the vm back when the panel restarted before the switch" do
      source, target = MoveSpec.setup
      vm = MoveSpec.vm
      source.power(vm.name, Hotdish::HostTypes::PowerAction::Shutdown)
      address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
      job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, created_at) VALUES (1, ?, 'app1', 'vm.move', 'running', 'josh', unixepoch() - 7200)", vm.id).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id, was_running) VALUES (?, 'app1', ?, 1, 2, ?, 1)", vm.id, job_id, address.id)
      Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
      source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
      target.discarded.should eq([{"app1", true}])
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE id = ?", address.id, as: String).should eq("free")
      Hotdish.db.reader.query_one("SELECT state FROM vm_moves WHERE job_id = ?", job_id, as: String).should eq("failed")
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("failed")
    end

    it "frees every address reserved on the target when the panel restarted before the switch" do
      source, _ = MoveSpec.setup
      vm = MoveSpec.vm
      source.power(vm.name, Hotdish::HostTypes::PowerAction::Shutdown)
      address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
      extra = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
      job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, created_at) VALUES (1, ?, 'app1', 'vm.move', 'running', 'josh', unixepoch() - 7200)", vm.id).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id, was_running) VALUES (?, 'app1', ?, 1, 2, ?, 1)", vm.id, job_id, address.id)
      Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE id = ?", extra.id, as: String).should eq("free")
      Hotdish::VMs::IpPool.addresses_for(vm.id).map(&.address).should eq(["10.0.0.2"])
    end

    it "finishes the cleanup when the panel restarted after the switch" do
      source, _ = MoveSpec.setup
      vm = MoveSpec.vm
      Hotdish.db.writer.exec("UPDATE vms SET host_id = 2 WHERE id = ?", vm.id)
      job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, created_at) VALUES (1, ?, 'app1', 'vm.move', 'running', 'josh', unixepoch() - 7200)", vm.id).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, state, was_running) VALUES (?, 'app1', ?, 1, 2, 'switched', 1)", vm.id, job_id)
      Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
      source.domain("app1").should be_nil
      Hotdish.db.reader.query_one("SELECT state FROM vm_moves WHERE job_id = ?", job_id, as: String).should eq("done")
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("moved")
      MoveSpec.audit("vm.moved").map(&.[0]).should eq(["ok"])
    end

    it "clears moves that an earlier version left unfinished" do
      MoveSpec.setup
      vm = MoveSpec.vm
      address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
      job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor) VALUES (1, ?, 'app1', 'vm.move', 'cancelled', 'josh')", vm.id).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id) VALUES (?, 'app1', ?, 1, 2, ?)", vm.id, job_id, address.id)
      Hotdish::VMs::Reconciler.run_on_boot
      Hotdish::VMs::Moving.active?(vm.id).should be_false
      Hotdish.db.reader.query_one("SELECT state FROM ips WHERE id = ?", address.id, as: String).should eq("free")
    end
  end
end

class NoTailscaleFake < Hotdish::FakeHost
  def move_info : Hotdish::HostTypes::MoveInfo
    Hotdish::HostTypes::MoveInfo.new(nil, ["203.0.113.50"], 900_i64 * 1024 * 1024 * 1024)
  end
end

describe "moving a vm with IPv6" do
  it "shows the target's IPv6 block in the plan and refuses a target without one" do
    MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    vm = MoveSpec.vm
    Hotdish::VMs::IpPool.ipv6_for(vm.id).should_not be_nil
    plan = Hotdish::VMs::Move.check(vm, 2_i64)
    plan.ready?.should be_false
    plan.problems.join.should contain("rack has no IPv6 block with a free address")
    Hotdish::VMs::Move.destinations(vm).first.reason.to_s.should contain("no IPv6 block")
    VMSpec.seed_ipv6(2_i64, "2001:db8:2:2::/64")
    plan = Hotdish::VMs::Move.check(vm, 2_i64)
    plan.problems.should be_empty
    plan.ipv6_block.should eq("2001:db8:2:2::/64")
    plan.old_ipv6.should eq(Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!.address)
    plan.ipv6_only.should be_false
  end

  it "refuses a target whose agent is too old for IPv6" do
    _, target = MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    VMSpec.seed_ipv6(2_i64, "2001:db8:2:2::/64")
    vm = MoveSpec.vm
    target.ipv6_supported = false
    Hotdish::VMs::Move.check(vm, 2_i64).problems.join.should contain("update rack first, its agent is too old to give VMs IPv6 addresses")
  end

  it "gives the vm a new IPv6 address on the target and moves both allocations" do
    source, target = MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    VMSpec.seed_ipv6(2_i64, "2a01:4f8:2:2::/64", "2a01:4f8:2:2::2", routed: true)
    firewall = Hotdish::Firewalls::Service.create("web6", [Hotdish::Firewalls::RuleInput.new("tcp", "443", "any")], VMSpec.actor)
    vm = MoveSpec.vm(firewall_ids: [firewall.id])
    old6 = Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!.address
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("succeeded"), job.log
    moved = Hotdish::VMs::Repo.find!(vm.id)
    moved.ip_address.should eq("10.0.1.2")
    new6 = moved.ipv6_address.not_nil!
    new6.should start_with("2a01:4f8:2:2:")
    held = Hotdish::VMs::IpPool.addresses_for(vm.id)
    held.map(&.address).sort.should eq(["10.0.1.2", new6].sort)
    held.all? { |entry| entry.state == "used" }.should be_true
    held.find(&.ipv6?).not_nil!.is_primary.should be_false
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips WHERE address = ?", old6, as: Int64).should eq(0)
    target.routed_ipv6.map(&.[1]).should eq([new6])
    target.filter_addresses("app1").sort.should eq(["10.0.1.2", new6].sort)
    netplan = target.file("app1", "/etc/netplan/50-hotdish.yaml").not_nil![0]
    netplan.should contain("10.0.1.2/28")
    netplan.should contain("#{new6}/128")
    netplan.should contain("2a01:4f8:2:2::2")
    job.log.should contain("at 10.0.1.2 and #{new6}")
    source.domain("app1").should be_nil
  end

  it "moves an IPv6-only vm with its IPv6 address as the main one" do
    _, target = MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    VMSpec.seed_ipv6(2_i64, "2001:db8:2:2::/64")
    created, _ = Hotdish::VMs::Service.create(VMSpec.params("app1", host_id: 1_i64, protect: false, ip_version: "ipv6"), VMSpec.actor)
    VMSpec.wait_idle
    vm = Hotdish::VMs::Repo.find!(created.id)
    vm.ip_address.should be_nil
    Hotdish.db.writer.exec("UPDATE ips SET state = 'excluded' WHERE subnet_id IN (SELECT id FROM subnets WHERE host_id = 2 AND family = 4)")
    plan = Hotdish::VMs::Move.check(vm, 2_i64)
    plan.problems.should be_empty
    plan.ipv6_only.should be_true
    plan.address.should be_nil
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("succeeded"), job.log
    moved = Hotdish::VMs::Repo.find!(vm.id)
    moved.ip_address.should be_nil
    new6 = moved.ipv6_address.not_nil!
    new6.should start_with("2001:db8:2:2:")
    Hotdish::VMs::IpPool.addresses_for(vm.id).map { |entry| {entry.address, entry.is_primary} }.should eq([{new6, true}])
    target.filter_addresses("app1").should eq([new6])
  end

  it "frees the new IPv6 address when the move fails" do
    _, target = MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    VMSpec.seed_ipv6(2_i64, "2001:db8:2:2::/64")
    vm = MoveSpec.vm
    old6 = Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!.address
    target.move_failure = "place"
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("failed")
    Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!.address.should eq(old6)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = 2 AND s.family = 6", as: Int64).should eq(0)
  end

  it "frees the reserved IPv6 address when the panel restarted before the switch" do
    source, _ = MoveSpec.setup
    VMSpec.seed_ipv6(1_i64, "2001:db8:1:1::/64")
    VMSpec.seed_ipv6(2_i64, "2001:db8:2:2::/64")
    vm = MoveSpec.vm
    source.power(vm.name, Hotdish::HostTypes::PowerAction::Shutdown)
    address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
    Hotdish::VMs::IpPool.reserve_ipv6(2_i64, vm.id)
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, created_at) VALUES (1, ?, 'app1', 'vm.move', 'running', 'josh', unixepoch() - 7200)", vm.id).last_insert_id
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id, was_running) VALUES (?, 'app1', ?, 1, 2, ?, 1)", vm.id, job_id, address.id)
    Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = 2 AND s.family = 6", as: Int64).should eq(0)
    Hotdish::VMs::IpPool.ipv6_for(vm.id).not_nil!.address.should start_with("2001:db8:1:1:")
  end
end

describe "moving a vm with extra disks and snapshots" do
  it "copies every disk file in one transfer, keeps the snapshots and moves the disk rows" do
    source, target = MoveSpec.setup
    vm = MoveSpec.with_layers
    names = source.move_source(vm.name).files.map(&.name)
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("succeeded"), job.log
    source.sent_files.should eq([names])
    names.each { |file| job.log.should contain("#{file}: ") }
    job.log.should contain("kept 1 snapshot: #{MoveSpec::SNAPSHOT}")
    target.data_disks("app1").transform_values(&.target).should eq({"data" => "vdb", "logs" => "vdc"})
    target.list_snapshots("app1").map(&.name).should eq([MoveSpec::SNAPSHOT])
    target.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
    Hotdish.db.reader.query_all("SELECT name, target, pending_start FROM vm_disks WHERE vm_id = ? ORDER BY name", vm.id, as: {String, String, Int64}).should eq([{"data", "vdb", 0_i64}, {"logs", "vdc", 0_i64}])
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM snapshot_autos WHERE vm_id = ? AND snapshot = ?", vm.id, MoveSpec::SNAPSHOT, as: Int64).should eq(1)
    Hotdish::Backups::ChainReset.at(vm.id).not_nil![1].should eq("moved")
    source.domain("app1").should be_nil
    source.discarded.should eq([{"app1", true}])
    source.discarded_files.should eq(names)
    target.discarded.should be_empty
    MoveSpec.audit("vm.move").first[1].should contain(%("snapshots":"1"))
  end

  it "switches nothing over when one disk's checksum doesn't match, and throws away every copy" do
    source, target = MoveSpec.setup
    vm = MoveSpec.with_layers
    names = source.move_source(vm.name).files.map(&.name)
    target.move_corrupt = "app1_logs.qcow2"
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("failed")
    job.error.to_s.should eq("the copy of app1_logs.qcow2 on rack doesn't match the one on local, so nothing was switched over")
    target.discarded.should eq([{"app1", false}])
    target.discarded_files.should eq(names)
    target.staged?("app1").should be_false
    target.domain("app1").should be_nil
    Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(1)
    source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
    source.list_snapshots("app1").map(&.name).should eq([MoveSpec::SNAPSHOT])
    source.data_disks("app1").keys.sort.should eq(["data", "logs"])
    Hotdish.db.reader.query_one("SELECT state FROM ips WHERE address = '10.0.1.2'", as: String).should eq("free")
  end

  it "removes the placed domain and every disk file from the new server when a later step fails" do
    source, target = MoveSpec.setup(Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), MoveSpec::QuietFake.new(2_i64, "rack", 0.0, 2))
    vm = MoveSpec.with_layers
    names = source.move_source(vm.name).files.map(&.name)
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor))
    job.status.should eq("failed")
    target.discarded.should eq([{"app1", true}])
    target.discarded_files.should eq(names)
    target.domain("app1").should be_nil
    target.data_disks("app1").should be_empty
    source.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vm_disks WHERE vm_id = ?", vm.id, as: Int64).should eq(2)
  end

  it "removes every disk file when the panel restarted before the switch" do
    source, target = MoveSpec.setup
    vm = MoveSpec.with_layers
    names = source.move_source(vm.name).files.map(&.name)
    address = Hotdish::VMs::IpPool.reserve(2_i64, vm.id, nil, false)
    job_id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, vm_id, vm_name, kind, status, actor, created_at) VALUES (1, ?, 'app1', 'vm.move', 'running', 'josh', unixepoch() - 7200)", vm.id).last_insert_id
    Hotdish.db.writer.exec("INSERT INTO vm_moves (vm_id, vm_name, job_id, source_host_id, target_host_id, address_id, was_running) VALUES (?, 'app1', ?, 1, 2, ?, 0)", vm.id, job_id, address.id)
    Hotdish::VMs::Reconciler.reconcile_job(Hotdish::Jobs.find(job_id).not_nil!)
    target.discarded.should eq([{"app1", true}])
    target.discarded_files.should eq(names)
  end
end

describe "moving a vm Hot Dish can't write network settings into" do
  it "needs consent, then starts it without waiting for its address and says what to type in" do
    source, target = MoveSpec.setup(Hotdish::FakeHost.new(1_i64, "local", 0.0, 1), MoveSpec::QuietFake.new(2_i64, "rack", 0.0, 2))
    vm = MoveSpec.vm
    Hotdish.db.writer.exec("UPDATE vms SET image_id = (SELECT id FROM images WHERE name = 'iso') WHERE id = ?", vm.id)
    vm = Hotdish::VMs::Repo.find!(vm.id)
    plan = Hotdish::VMs::Move.check(vm, 2_i64)
    plan.problems.should be_empty
    plan.manual_network.should be_true
    plan.new_prefix.should eq(28)
    plan.new_gateway.should eq("10.0.1.1")
    expect_raises(Hotdish::VMs::ValidationError, /set the address from its Console/) { Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor) }
    job = MoveSpec.job(Hotdish::VMs::Move.start(vm, 2_i64, nil, false, "app1", VMSpec.actor, network_by_hand: true))
    job.status.should eq("succeeded"), job.log
    job.log.should contain("Set these from app1's Console after the move: address 10.0.1.2/28, gateway 10.0.1.1")
    job.log.should contain("didn't wait for its guest agent")
    target.domain("app1").not_nil!.state.should eq(Hotdish::HostTypes::DomainState::Running)
    target.file("app1", "/etc/netplan/50-hotdish.yaml").should be_nil
    Hotdish::VMs::Repo.find!(vm.id).host_id.should eq(2)
    MoveSpec.audit("vm.move").last[1].should contain(%("network_by_hand":"yes"))
    source.domain("app1").should be_nil
  end

  it "doesn't show the settings for a vm Hot Dish can set up itself" do
    MoveSpec.setup
    plan = Hotdish::VMs::Move.check(MoveSpec.vm, 2_i64, probe: false)
    plan.manual_network.should be_false
    plan.new_gateway.should be_nil
  end
end
