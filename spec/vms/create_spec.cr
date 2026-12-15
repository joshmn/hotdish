require "./support/all"

private def vm_count : Int64
  Hotdish.db.reader.scalar("SELECT COUNT(*) FROM vms").as(Int64)
end

describe Hotdish::VMs::Service do
  describe "create" do
    it "validates names" do
      VMSpec.setup
      VMSpec.seed_pool
      ["Web01", "1web", "web_01", "", "-web", "a" * 64, "web.01"].each do |bad|
        expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params(bad), VMSpec.actor) }
      end
      vm_count.should eq(0)
    end

    it "shares its name rules with restore as a new vm" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish::VMs::Service::NAME_PATTERN.should eq(Hotdish::VMs::Names::PATTERN)
      expect_raises(Hotdish::VMs::ValidationError, Hotdish::VMs::Names::RULES) { Hotdish::VMs::Service.create(VMSpec.params("9lives"), VMSpec.actor) }
    end

    it "accepts the longest allowed name" do
      VMSpec.setup
      VMSpec.seed_pool
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("a" + "b" * 62), VMSpec.actor)
      vm.name.size.should eq(63)
      VMSpec.wait_idle
    end

    it "keeps a copy of the defaults it was made with" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish::Settings.set("vm.vcpus", "3")
      Hotdish::Settings.set("capacity.vcpu_ratio", "6")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::Settings.set("vm.vcpus", "8")
      kept = Hotdish::VMs::CreatedWith.for(vm.id).as(Hash(String, String))
      kept["vm.vcpus"].should eq("3")
      kept["capacity.vcpu_ratio"].should eq("6")
      kept["version"].should eq(Hotdish::VERSION)
      Hotdish.db.writer.exec("UPDATE vms SET created_with = NULL WHERE id = ?", vm.id)
      Hotdish::VMs::CreatedWith.for(vm.id).should be_nil
    end

    it "records who started it, from where, on the job and on the audit row the job writes" do
      VMSpec.setup
      VMSpec.seed_pool
      actor = Hotdish::Audit::Actor.new("josh", "203.0.113.9", "deploy")
      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01"), actor)
      VMSpec.wait_idle
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.source_ip.should eq("203.0.113.9")
      job.token_name.should eq("deploy")
      job.subject.should eq(Hotdish::Jobs::Subject.vm(vm.id, "web01"))
      row = Hotdish.db.reader.query_one("SELECT source_ip, token_name FROM audit_log WHERE action = 'vm.created' ORDER BY id DESC LIMIT 1", as: {String?, String?})
      row.should eq({"203.0.113.9", "deploy"})
    end

    it "enforces global uniqueness" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::ValidationError, /already a VM named/) { Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor) }
      vm_count.should eq(1)
    end

    it "refuses a name that already exists as a libvirt domain" do
      host = VMSpec.setup
      VMSpec.seed_pool
      host.add_domain("web01")
      expect_raises(Hotdish::VMs::ValidationError, /Adopt/) { Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor) }
    end

    it "builds the provision spec and ends ready" do
      host = VMSpec.setup
      VMSpec.seed_pool(gateway: "10.0.0.1", excluded: ["10.0.0.2"])
      key = VMSpec.seed_key("laptop")
      VMSpec.seed_key("desktop", "AAAAdifferentblob")
      script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)

      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01", ssh_key_ids: [key.id], script_id: script.id, vcpus: 4, ram_mb: 4096_i64, disk_gb: 40_i64), VMSpec.actor)
      vm.status.should eq("provisioning")
      vm.protected.should be_true
      vm.ip_address.should eq("10.0.0.3")
      vm.mac.should match(/\A52:54:00(:[0-9a-f]{2}){3}\z/)
      VMSpec.wait_idle

      host.provisioned.size.should eq(1)
      spec = host.provisioned.first
      spec.name.should eq("web01")
      spec.vcpus.should eq(4)
      spec.ram_mb.should eq(4096)
      spec.disk_gb.should eq(40)
      spec.username.should eq("ubuntu")
      spec.image.username.should eq("ubuntu")
      spec.image.name.should eq("ubuntu-24.04")
      spec.image.path.should eq(File.join(Hotdish::Paths.images, "noble-server-cloudimg-amd64.img"))
      spec.network.address.should eq("10.0.0.3")
      spec.network.prefix.should eq(28)
      spec.network.gateway.should eq("10.0.0.1")
      spec.network.dns.should eq(["1.1.1.1", "9.9.9.9"])
      spec.network.mac.should eq(vm.mac)
      spec.network.bridge.should eq("br0")
      spec.ssh_keys.should eq([key.public_key])
      spec.hotdish_public_key.should eq("ssh-ed25519 AAAAhotdishkey hotdish")
      spec.tailscale_auth_key.should eq("tskey-auth-spec")
      spec.startup_scripts.map(&.name).should eq(["Guest baseline", "rails"])
      spec.startup_scripts.first.body.should contain("ufw")
      spec.virt_type.should eq("auto")
      spec.cpu_mode.should eq("host-model")
      spec.return_memory.should be_true

      final = Hotdish::VMs::Repo.find!(vm.id)
      final.status.should eq("ready")
      final.uuid.should eq("uuid-web01")
      final.tailscale_ip.should eq("100.101.102.103")
      final.ip_address.should eq("10.0.0.3")
      Hotdish::VMs::IpPool.address_for(vm.id).not_nil!.state.should eq("used")
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM backup_schedules WHERE vm_id = ?", vm.id).as(Int64).should eq(1)
      Hotdish::Jobs.find(job_id).not_nil!.status.should eq("succeeded")
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.create' AND result = 'ok'").as(Int64).should eq(1)
    end

    it "uses the host's own CPU model and memory setting over the Defaults page" do
      host = VMSpec.setup
      VMSpec.seed_pool
      Hotdish::VMs::HostDefaults.set_cpu_mode(host.id, "host-passthrough", VMSpec.actor)
      Hotdish::VMs::HostDefaults.set_return_memory(host.id, false, VMSpec.actor)
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      spec = host.provisioned.first
      spec.cpu_mode.should eq("host-passthrough")
      spec.return_memory.should be_false
      created = Hotdish::VMs::CreatedWith.for(vm.id).not_nil!
      created["vm.cpu_mode"].should eq("host-passthrough")
      created["host.return_memory"].should eq("false")
    end

    it "skips baseline and the tailscale key when asked" do
      host = VMSpec.setup
      VMSpec.seed_pool
      Hotdish::Settings.delete("tailscale.auth_key")
      Hotdish::VMs::Service.create(VMSpec.params("web01", baseline: false), VMSpec.actor)
      VMSpec.wait_idle
      spec = host.provisioned.first
      spec.startup_scripts.should be_empty
      spec.tailscale_auth_key.should be_nil
    end

    it "uses all ssh keys when none are chosen and honors the username override" do
      host = VMSpec.setup
      VMSpec.seed_pool
      VMSpec.seed_key("laptop")
      VMSpec.seed_key("desktop", "AAAAdifferentblob")
      Hotdish::Settings.set("vm.username", "deploy")
      Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      host.provisioned.first.ssh_keys.size.should eq(2)
      host.provisioned.first.username.should eq("deploy")
    end

    it "uses the address you pick" do
      VMSpec.setup
      VMSpec.seed_pool
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", address: "10.0.0.9"), VMSpec.actor)
      vm.ip_address.should eq("10.0.0.9")
      VMSpec.wait_idle
    end

    it "marks the VM failed when provisioning fails and keeps the address for cleanup" do
      host = VMSpec.setup
      VMSpec.seed_pool
      host.provision_error = "virt-install blew up"
      vm, job_id = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find!(vm.id).status.should eq("failed")
      job = Hotdish::Jobs.find(job_id).not_nil!
      job.status.should eq("failed")
      job.error.should eq("virt-install blew up")
      Hotdish::VMs::IpPool.address_for(vm.id).not_nil!.state.should eq("reserved")
      Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = 'vm.created' AND result = 'failed'").as(Int64).should eq(1)
    end

    it "raises PoolEmptyError before creating anything" do
      host = VMSpec.setup
      VMSpec.seed_pool(cidr: "10.0.0.0/30", gateway: "10.0.0.1")
      Hotdish::VMs::Service.create(VMSpec.params("one"), VMSpec.actor)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::PoolEmptyError) { Hotdish::VMs::Service.create(VMSpec.params("two"), VMSpec.actor) }
      Hotdish::VMs::Repo.find_by_name?("two").should be_nil
      Hotdish::Jobs.recent.count { |job| job.vm_name == "two" }.should eq(0)
      host.provisioned.map(&.name).should eq(["one"])
    end

    it "raises CapacityError with the reasons" do
      VMSpec.setup(VMSpec::StubHost.new(total_mb: 4096_i64, cpus: 1))
      VMSpec.seed_pool
      error = expect_raises(Hotdish::VMs::CapacityError) do
        Hotdish::VMs::Service.create(VMSpec.params("web01", vcpus: 16, ram_mb: 8192_i64), VMSpec.actor)
      end
      error.reasons.size.should eq(2)
      Hotdish::VMs::Repo.find_by_name?("web01").should be_nil
    end

    it "picks the host with the most free RAM that passes capacity" do
      small = VMSpec::StubHost.new(1_i64, "local", 8192_i64, 4000_i64)
      big = VMSpec::StubHost.new(2_i64, "pv2", 65536_i64, 1000_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
      VMSpec.setup(small)
      Hotdish::Hosts.register(big)
      VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
      VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      vm.host_id.should eq(2)
      vm.ip_address.should eq("10.0.1.2")
      VMSpec.wait_idle
      big.provisioned.size.should eq(1)
      small.provisioned.should be_empty
    end

    it "skips hosts that don't fit when choosing" do
      full = VMSpec::StubHost.new(1_i64, "local", 8192_i64, 6000_i64)
      roomy = VMSpec::StubHost.new(2_i64, "pv2", 16384_i64, 8000_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
      VMSpec.setup(full)
      Hotdish::Hosts.register(roomy)
      VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
      VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", ram_mb: 4096_i64), VMSpec.actor)
      vm.host_id.should eq(2)
      VMSpec.wait_idle
    end

    it "skips hosts with no free addresses and hosts that don't have the requested address" do
      full = VMSpec::StubHost.new(1_i64, "local", 65536_i64, 0_i64)
      other = VMSpec::StubHost.new(2_i64, "pv2", 16384_i64, 0_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
      VMSpec.setup(full)
      Hotdish::Hosts.register(other)
      VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      vm.host_id.should eq(2)
      VMSpec.wait_idle
      VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web02", address: "10.0.1.9"), VMSpec.actor)
      vm.host_id.should eq(2)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::ValidationError, /isn't in any online host's IP pool/) { Hotdish::VMs::Service.create(VMSpec.params("web03", address: "172.16.0.9"), VMSpec.actor) }
    end

    it "counts VMs that are still provisioning when checking capacity" do
      VMSpec.setup(VMSpec::StubHost.new(total_mb: 8192_i64))
      VMSpec.seed_pool
      Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, status) VALUES (1, 'queued', '52:54:00:00:00:01', 1, 1, 5000, 10, 'provisioning')")
      expect_raises(Hotdish::VMs::CapacityError, /RAM/) { Hotdish::VMs::Service.create(VMSpec.params("web01", ram_mb: 2048_i64), VMSpec.actor) }
      Hotdish::VMs::Service.create(VMSpec.params("web02", ram_mb: 1024_i64), VMSpec.actor)
      VMSpec.wait_idle
    end

    it "stores the username on the VM" do
      host = VMSpec.setup
      VMSpec.seed_pool
      Hotdish::Settings.set("vm.username", "deploy")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      VMSpec.wait_idle
      Hotdish::VMs::Repo.find!(vm.id).username.should eq("deploy")
    end

    it "honors an explicit host id" do
      first = VMSpec::StubHost.new(1_i64, "local", 8192_i64, 0_i64)
      second = VMSpec::StubHost.new(2_i64, "pv2", 65536_i64, 0_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
      VMSpec.setup(first)
      Hotdish::Hosts.register(second)
      VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", host_id: 1_i64), VMSpec.actor)
      vm.host_id.should eq(1)
      VMSpec.wait_idle
      expect_raises(Hotdish::VMs::ValidationError, /isn't connected/) { Hotdish::VMs::Service.create(VMSpec.params("web02", host_id: 9_i64), VMSpec.actor) }
    end

    it "refuses a host that isn't taking new VMs" do
      first = VMSpec::StubHost.new(1_i64, "local", 65536_i64, 0_i64)
      second = VMSpec::StubHost.new(2_i64, "pv2", 8192_i64, 0_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind) VALUES (2, 'pv2', 'remote')")
      VMSpec.setup(first)
      Hotdish::Hosts.register(second)
      VMSpec.seed_pool(1_i64, "10.0.0.0/28", "10.0.0.1")
      VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
      Hotdish::VMs::Intake.set(1_i64, false, VMSpec.actor)
      expect_raises(Hotdish::VMs::ValidationError, "local isn't taking new VMs. Turn on Accept new VMs on its Settings tab to use it.") do
        Hotdish::VMs::Service.create(VMSpec.params("web01", host_id: 1_i64), VMSpec.actor)
      end
      expect_raises(Hotdish::VMs::ValidationError, /local isn't taking new VMs/) do
        Hotdish::VMs::Service.create(VMSpec.params("web01", address: "10.0.0.5"), VMSpec.actor)
      end
      vm_count.should eq(0)
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      vm.host_id.should eq(2)
      VMSpec.wait_idle
      first.provisioned.should be_empty
    end

    it "refuses when no online host is taking new VMs" do
      VMSpec.setup
      VMSpec.seed_pool
      Hotdish::VMs::Intake.set(1_i64, false, VMSpec.actor)
      expect_raises(Hotdish::VMs::ValidationError, /local isn't taking new VMs/) { Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor) }
      second = VMSpec::StubHost.new(2_i64, "pv2", 8192_i64, 0_i64)
      Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, accepts_new_vms) VALUES (2, 'pv2', 'remote', 0)")
      Hotdish::Hosts.register(second)
      expect_raises(Hotdish::VMs::ValidationError, /none of the online hosts are taking new VMs/) { Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor) }
      Hotdish::VMs::Intake.set(1_i64, true, VMSpec.actor)
      vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
      vm.host_id.should eq(1)
      VMSpec.wait_idle
    end

    it "audits turning new VMs off and on" do
      VMSpec.setup
      Hotdish::VMs::Intake.accepts?(1_i64).should be_true
      Hotdish::VMs::Intake.set(1_i64, false, VMSpec.actor).should eq("local")
      Hotdish::VMs::Intake.accepts?(1_i64).should be_false
      Hotdish::VMs::Intake.set(1_i64, true, VMSpec.actor)
      rows = Hotdish.db.reader.query_all("SELECT target, details FROM audit_log WHERE action = 'host.accepts_vms' ORDER BY id", as: {String, String})
      rows.map(&.[0]).should eq(["host:local", "host:local"])
      rows.map { |row| JSON.parse(row[1])["on"].as_s }.should eq(["off", "on"])
    end

    it "generates unique MACs" do
      VMSpec.setup
      VMSpec.seed_pool(cidr: "10.0.0.0/26", gateway: "10.0.0.1")
      macs = (1..12).map do |index|
        vm, _ = Hotdish::VMs::Service.create(VMSpec.params("vm#{index}"), VMSpec.actor)
        vm.mac
      end
      macs.uniq.size.should eq(12)
      VMSpec.wait_idle
    end

    it "validates sizes" do
      VMSpec.setup
      VMSpec.seed_pool
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params("web01", vcpus: 0), VMSpec.actor) }
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params("web01", ram_mb: 64_i64), VMSpec.actor) }
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::VMs::Service.create(VMSpec.params("web01", disk_gb: 1_i64), VMSpec.actor) }
    end
  end
end

describe "a new VM's restore drills" do
  it "start off" do
    VMSpec.setup
    VMSpec.seed_pool
    vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01"), VMSpec.actor)
    VMSpec.wait_idle
    Hotdish.db.reader.query_one("SELECT drill_interval_days FROM backup_schedules WHERE vm_id = ?", vm.id, as: Int32).should eq(0)
  end
end
