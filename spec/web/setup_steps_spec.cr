require "log/spec"
require "./support/http"
require "../../src/hotdish/fake_host/fake_host"
require "../local_host/support/builders"

private alias Steps = Hotdish::Web::Presenters::SetupSteps

private def facts(ip : String? = "203.0.113.26", scripts : Array(String) = [] of String, baseline : Bool = false, firewalls : Array(String) = [] of String, tailscale : Bool = false) : Steps::Facts
  Steps::Facts.new(ip, 80_i64, "Ubuntu 24.04", scripts, baseline, firewalls, tailscale)
end

private def marks(*items : {String, Int64}) : Array(Hotdish::Jobs::PhaseMark)
  items.to_a.map { |(phase, at)| Hotdish::Jobs::PhaseMark.new(phase, at) }
end

private def job(status : String = "running", kind : String = "vm.create", error : String? = nil, finished_at : Int64? = nil, log : String = "") : Hotdish::Jobs::Job
  WebSpec.job(status: status, kind: kind, error: error, log: log).copy_with(finished_at: finished_at)
end

private def statuses(view : Steps::View) : Hash(String, String)
  view.shown.to_h { |row| {row.step.key, row.status.key} }
end

private def row(view : Steps::View, key : String) : Steps::Row
  view.rows.find! { |item| item.step.key == key }
end

private def emitted(host : Hotdish::FakeHost, spec : Hotdish::HostTypes::ProvisionSpec) : Array(String)
  reporter = Hotdish::Jobs::MemoryReporter.new
  host.provision(spec, reporter)
  reporter.updates.map(&.phase)
end

describe Hotdish::Web::Presenters::SetupSteps do
  describe "phase coverage" do
    it "names a step for every phase a FakeHost create emits" do
      host = Hotdish::FakeHost.new(1_i64, "fake", 0.0, 7)
      scripts = [Hotdish::HostTypes::StartupScript.new("Guest baseline", "echo a"), Hotdish::HostTypes::StartupScript.new("20-node", "echo b")]
      locked = emitted(host, SpecSupport::Builders.spec(name: "app01", scripts: scripts, tailscale_key: "tskey-x"))
      firewalled = emitted(host, SpecSupport::Builders.spec("app02").copy_with(firewall_rules: [Hotdish::HostTypes::FirewallRule.new("tcp", 22)]))
      phases = (locked + firewalled).uniq
      phases.should contain("preparing disk")
      phases.should contain("applying the firewall")
      phases.should contain("locking the VM to its address")
      phases.should contain("installing tailscale")
      phases.each do |phase|
        Steps.step_for("vm.create", phase).should_not(be_nil, "no step for #{phase.inspect}")
        Steps.step_for("vm.reinstall", phase).should_not(be_nil, "no step for #{phase.inspect}")
      end
    end

    it "names a step for every phase the panel and the local host add around provisioning" do
      [
        "setting up vlan 12 on pv-01",
        "routing IPv6 to the VM on pv-01",
        "downloading Ubuntu 24.04, the first VM to use it on this host has to wait for this",
        "fetching checksums",
        "downloading noble-server-cloudimg-amd64.img",
        "downloading",
        "swapping in noble-server-cloudimg-amd64.img",
        "preparing disk",
        "writing the cloud-init settings",
        "creating the VM on kvm",
        "creating the VM on qemu",
        "setting speed limits",
        "applying the firewall",
        "locking the VM to its address",
        "waiting for guest agent",
        "waiting for cloud-init",
        "running startup script 2 (20-node)",
        "installing tailscale",
        "joining your tailnet",
        "letting the extra addresses through the traffic filter",
        "writing the extra addresses into web01",
        "reading the VM's network info",
        "checking the firewall",
        "removing the old disk",
        "deleting snapshots",
        "adding the extra addresses back",
        "putting web01 back on office",
        "applying the network config",
      ].each do |phase|
        Steps.step_for("vm.create", phase).should_not(be_nil, "no step for #{phase.inspect}")
      end
    end

    it "keeps vlan and ipv6 setup on the create step and the image download on its own" do
      Steps.step_for("vm.create", "setting up vlan 4 on pv-01").not_nil!.key.should eq("create")
      Steps.step_for("vm.create", "routing IPv6 to the VM on pv-01").not_nil!.key.should eq("create")
      Steps.step_for("vm.create", "fetching checksums").not_nil!.key.should eq("download")
      Steps.step_for("vm.create", "running startup script 1 (Guest baseline)").not_nil!.key.should eq("scripts")
      Steps.step_for("vm.create", "joining your tailnet").not_nil!.key.should eq("tailscale")
      Steps.step_for("vm.create", "waiting for cloud-init").not_nil!.key.should eq("boot")
    end

    it "returns nothing for a phase it doesn't know" do
      Steps.step_for("vm.create", "reticulating splines").should be_nil
    end

    it "maps the restore phases from the backup pipeline" do
      {
        "setting up vlan 12 on pv-01"                            => "download",
        "checking backup"                                        => "download",
        "download, decrypt and decompress"                       => "download",
        "checking the image"                                     => "check",
        "download, decrypt and decompress (1 of 3)"              => "download",
        "checking the image (1 of 3)"                            => "download",
        "download, decrypt and decompress (2 of 3)"              => "apply",
        "checking the image (2 of 3)"                            => "apply",
        "applying changes (2 of 3)"                              => "apply",
        "download, decrypt and decompress (12 of 14)"            => "apply",
        "download, decrypt and decompress sdb (3 of 3)"          => "apply",
        "checking the rebuilt disk"                              => "check",
        "checking the rebuilt disk sdb"                          => "check",
        "resetting identity"                                     => "identity",
        "creating the vm"                                        => "create",
        "starting vm"                                            => "create",
        "waiting for guest agent"                                => "create",
        "locking the vm to its addresses"                        => "finish",
        "letting the extra addresses through the traffic filter" => "finish",
        "downloading"                                            => "download",
        "decrypting"                                             => "download",
        "unpacking disk"                                         => "download",
        "applying changes (2 of 2)"                              => "apply",
        "starting web01-restored"                                => "create",
        "creating the VM"                                        => "create",
      }.each do |phase, key|
        Steps.step_for("restore", phase).try(&.key).should eq(key), "wrong step for #{phase.inspect}"
      end
    end

    it "agrees with the restore pipeline source" do
      paths = Dir.glob("src/hotdish/backups/pipeline/*.cr") << "src/hotdish/backups/restore_downloader.cr"
      source = paths.map { |path| File.read(path) }.join("\n")
      literals = source.scan(/reporter\.phase\("([^"]+)"\)/).map(&.[1].sub(/\#\{.*/, ""))
      literals.should contain("resetting identity")
      restore_side = ["checking backup", "checking the image", "applying changes", "resetting identity", "creating the vm", "starting vm", "waiting for guest agent"]
      restore_side.each { |phase| literals.should contain(phase) }
      restore_side.each { |phase| Steps.step_for("restore", phase).should_not be_nil }
    end
  end

  describe "build" do
    it "marks finished steps, the running one and the ones still to come" do
      view = Steps.build(job, facts(scripts: ["20-node"], baseline: true), marks({"preparing disk", 100_i64}, {"writing the cloud-init settings", 103_i64}, {"creating the VM on kvm", 104_i64}, {"waiting for guest agent", 108_i64}), 120_i64)
      statuses(view).should eq({"disk" => "done", "cloud_init" => "done", "create" => "done", "boot" => "running", "scripts" => "waiting", "finish" => "waiting"})
      row(view, "disk").seconds.should eq(3)
      row(view, "create").seconds.should eq(4)
      row(view, "boot").seconds.should eq(12)
      view.current.not_nil!.step.key.should eq("boot")
    end

    it "shows nothing running before the first phase" do
      view = Steps.build(job(status: "waiting"), facts, [] of Hotdish::Jobs::PhaseMark, 120_i64)
      statuses(view).values.uniq.should eq(["waiting"])
      view.current.should be_nil
    end

    it "hides the download until it shows up and hides the tailnet without a key" do
      view = Steps.build(job, facts, marks({"preparing disk", 100_i64}), 101_i64)
      view.shown.map(&.step.key).should eq(["disk", "cloud_init", "create", "boot", "finish"])
      row(view, "download").shown.should be_false
      downloading = Steps.build(job, facts, marks({"downloading Ubuntu 24.04, the first VM to use it on this host has to wait for this", 100_i64}), 105_i64)
      downloading.shown.first.step.key.should eq("download")
      statuses(downloading)["download"].should eq("running")
    end

    it "shows scripts and the tailnet from what the VM has" do
      view = Steps.build(job, facts(baseline: true, tailscale: true), marks({"preparing disk", 100_i64}), 101_i64)
      view.shown.map(&.step.key).should eq(["disk", "cloud_init", "create", "boot", "scripts", "tailscale", "finish"])
      row(view, "scripts").detail.should eq("")
      Steps.build(job, facts(scripts: ["Guest baseline", "20-node"], baseline: true), [] of Hotdish::Jobs::PhaseMark).rows.find! { |item| item.step.key == "scripts" }.idle.should eq("Guest baseline, 20-node")
    end

    it "skips optional steps it never saw once the job is done" do
      view = Steps.build(job(status: "succeeded", finished_at: 130_i64), facts(baseline: true, tailscale: true), marks({"preparing disk", 100_i64}, {"writing the cloud-init settings", 101_i64}, {"creating the VM on kvm", 102_i64}, {"waiting for cloud-init", 103_i64}, {"running startup script 1 (Guest baseline)", 110_i64}, {"reading the VM's network info", 120_i64}), 500_i64)
      statuses(view).should eq({"disk" => "done", "cloud_init" => "done", "create" => "done", "boot" => "done", "scripts" => "done", "tailscale" => "skipped", "finish" => "done"})
      row(view, "finish").seconds.should eq(10)
    end

    it "describes the create step from the VM's firewall and address" do
      view = Steps.build(job, facts(firewalls: ["web-only"]), marks({"preparing disk", 100_i64}), 101_i64)
      row(view, "create").idle.should eq("Firewall web-only, locked to 203.0.113.26")
      row(view, "disk").idle.should eq("80 GB from Ubuntu 24.04")
      Steps.build(job, facts(ip: nil), [] of Hotdish::Jobs::PhaseMark).rows.find! { |item| item.step.key == "create" }.idle.should eq("")
    end

    it "shows the live phase on the running step" do
      view = Steps.build(job, facts, marks({"waiting for guest agent", 100_i64}, {"waiting for cloud-init", 110_i64}), 120_i64)
      row(view, "boot").detail.should eq("Guest agent answered, cloud-init is running")
      script = Steps.build(job, facts(baseline: true), marks({"running startup script 2 (20-node)", 100_i64}), 105_i64)
      row(script, "scripts").detail.should eq("Running startup script 2 (20-node)")
    end

    it "keeps the longer text when a bare progress phase follows a named one" do
      view = Steps.build(job, facts, marks({"downloading noble.img", 100_i64}, {"downloading", 102_i64}), 110_i64)
      row(view, "download").detail.should eq("Downloading noble.img")
      row(view, "download").seconds.should eq(10)
    end

    it "does not count network setup at the start as having passed the earlier steps" do
      early = Steps.build(job, facts, marks({"setting up vlan 4 on pv-01", 100_i64}), 103_i64)
      statuses(early).should eq({"disk" => "waiting", "cloud_init" => "waiting", "create" => "running", "boot" => "waiting", "finish" => "waiting"})
      later = Steps.build(job, facts, marks({"setting up vlan 4 on pv-01", 100_i64}, {"preparing disk", 103_i64}), 110_i64)
      statuses(later)["disk"].should eq("running")
      statuses(later)["create"].should eq("waiting")
      row(later, "create").seconds.should eq(3)
      row(later, "disk").seconds.should eq(7)
    end

    it "attaches an unknown phase to the current step and logs it once" do
      list = marks({"preparing disk", 100_i64}, {"reticulating splines", 104_i64}, {"writing the cloud-init settings", 106_i64})
      view = nil
      ::Log.capture("web.setup_steps", ::Log::Severity::Warn) do |logs|
        view = Steps.build(job, facts, list, 110_i64)
        Steps.build(job, facts, list, 111_i64)
        logs.check(:warn, /reticulating splines/)
        logs.empty
      end
      built = view.not_nil!
      row(built, "disk").seconds.should eq(6)
      statuses(built)["disk"].should eq("done")
      statuses(built)["cloud_init"].should eq("running")
      first = Steps.build(job, facts, marks({"warming up the thing", 100_i64}), 101_i64)
      statuses(first).values.count("running").should eq(1)
    end

    it "marks the failed step and carries the error" do
      view = Steps.build(job(status: "failed", error: "the guest agent never answered", finished_at: 140_i64), facts, marks({"preparing disk", 100_i64}, {"writing the cloud-init settings", 101_i64}, {"creating the VM on kvm", 102_i64}, {"waiting for guest agent", 105_i64}), 500_i64)
      statuses(view).should eq({"disk" => "done", "cloud_init" => "done", "create" => "done", "boot" => "failed", "finish" => "waiting"})
      view.failed.should be_true
      view.error.should eq("The guest agent never answered.")
      row(view, "boot").detail.should eq("The guest agent never answered.")
      row(view, "boot").seconds.should eq(35)
    end

    it "blames no step when nothing was reported" do
      view = Steps.build(job(status: "failed", error: nil, finished_at: 140_i64), facts, [] of Hotdish::Jobs::PhaseMark)
      statuses(view).values.uniq.should eq(["waiting"])
      view.failed.should be_true
      view.error.should eq("Stopped here.")
    end

    it "builds the restore steps and shows apply changes only for chains" do
      single = Steps.build(job(kind: "restore"), facts, marks({"checking backup", 100_i64}, {"download, decrypt and decompress", 101_i64}, {"checking the image", 110_i64}), 112_i64)
      single.kind.should eq("restore")
      single.shown.map(&.step.label).should eq(["Download the backup", "Check the disk", "Reset identity", "Create and start the VM", "Finish up"])
      statuses(single)["check"].should eq("running")
      chain = Steps.build(job(kind: "restore", log: "this backup builds on 2 earlier backups"), facts, marks({"checking backup", 100_i64}, {"download, decrypt and decompress (1 of 3)", 101_i64}), 105_i64)
      chain.shown.map(&.step.key).should eq(["download", "apply", "check", "identity", "create", "finish"])
      applying = Steps.build(job(kind: "restore"), facts, marks({"download, decrypt and decompress (1 of 2)", 100_i64}, {"download, decrypt and decompress (2 of 2)", 110_i64}, {"applying changes (2 of 2)", 120_i64}), 130_i64)
      statuses(applying)["apply"].should eq("running")
      statuses(applying)["download"].should eq("done")
      row(applying, "apply").seconds.should eq(20)
    end

    it "gives the client the same rules the server uses" do
      view = Steps.build(job, facts, [] of Hotdish::Jobs::PhaseMark)
      config = JSON.parse(view.config)
      config["steps"].as_a.map(&.["k"].as_s).should eq(Steps::CREATE_STEPS.map(&.key))
      config["rules"].as_a.size.should eq(Steps::CREATE_RULES.size)
      config["statuses"]["running"]["row"].as_s.should contain("bg-warning-subtle")
      restore = JSON.parse(Steps.build(job(kind: "restore"), facts, [] of Hotdish::Jobs::PhaseMark).config)
      restore["rules"].as_a.first["r"].as_s.should contain("1 of")
    end
  end

  describe "the provisioning page" do
    it "renders the step list, the log tools and keeps the job hooks" do
      vm = WebSpec.vm(status: "provisioning")
      page = Hotdish::Web::Presenters::VmPage.new(vm, "overview")
      page.host_name = "local"
      page.image_name = "ubuntu-24.04"
      page.script_names = ["20-node"]
      page.active_job = WebSpec.job(log: "#{WebSpec::XSS}\n")
      html = WebSpec.render_vm_show(page)
      html.should contain(%(data-job-id="7"))
      html.should contain("data-reload-on-finish")
      html.should_not contain("data-job-progress")
      html.should contain("data-job-log")
      html.should contain(%(<span class="dot bg-warning"></span>Setting up))
      html.should contain("You can leave this page, it keeps going.")
      html.should contain(%(<dt class="col-4">Login</dt>))
      html.should contain("The setup disk gets deleted once the VM is ready")
      html.should contain(%(data-setup-steps="))
      html.should contain(%(data-step="disk"))
      html.should contain("Prepare the disk")
      html.should contain("Wait for the first boot")
      html.should contain(%(<span class="visually-hidden" data-step-status-text>Waiting</span>))
      html.should contain(%(aria-label="Setup steps"))
      html.should contain(%(data-log-follow))
      html.should contain(%(data-copy="#job_log"))
      html.should contain(%(href="/jobs/7/log.txt"))
      html.should contain("Guest baseline")
      html.should_not contain(WebSpec::XSS)
    end

    it "highlights the running step and says which step failed on a failed job" do
      vm = WebSpec.vm(status: "provisioning")
      Hotdish.db.writer.exec("INSERT INTO jobs (id, host_id, kind, status, actor) VALUES (31, 1, 'vm.create', 'running', 'josh')")
      Hotdish.db.writer.exec("INSERT INTO job_phases (job_id, phase, at) VALUES (31, 'preparing disk', 100), (31, 'writing the cloud-init settings', 102)")
      page = Hotdish::Web::Presenters::VmPage.new(vm, "overview")
      page.host_name = "local"
      page.image_name = "ubuntu-24.04"
      page.active_job = WebSpec.job(id: 31_i64)
      html = WebSpec.render_vm_show(page)
      html.should contain(%(data-step="cloud_init" data-status="running"))
      html.should contain("bg-warning-subtle")
      html.should contain(%(aria-current="step"))
      failed = Hotdish::Web::Presenters::VmPage.new(WebSpec.vm(status: "failed"), "overview")
      failed.host_name = "local"
      failed.image_name = "ubuntu-24.04"
      failed.failed_job = WebSpec.job(id: 31_i64, status: "failed", error: "disk full")
      page_html = WebSpec.render_vm_show(failed)
      page_html.should contain(%(data-step="cloud_init" data-status="failed"))
      page_html.should contain("Disk full.")
    end
  end

  describe "the log download" do
    before_each do
      WebHttp.setup
    end

    it "sends the log as a text attachment to a signed in user" do
      id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, log) VALUES (1, 'vm.create', 'running', 'josh', ?)", "10:00:00 preparing disk\n<b>raw</b>\n").last_insert_id
      reply = WebBrowser.session.get("/jobs/#{id}/log.txt")
      reply.status.should eq(200)
      reply.headers["Content-Type"].should start_with("text/plain")
      reply.headers["Content-Disposition"].should eq(%(attachment; filename="job-#{id}-log.txt"))
      reply.headers["X-Content-Type-Options"].should eq("nosniff")
      reply.body.should eq("10:00:00 preparing disk\n<b>raw</b>\n")
    end

    it "turns away someone who isn't signed in" do
      id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, log) VALUES (1, 'vm.create', 'running', 'josh', 'secret line')").last_insert_id
      reply = WebBrowser.new.get("/jobs/#{id}/log.txt")
      reply.status.should_not eq(200)
      reply.body.should_not contain("secret line")
    end

    it "says so when there's no such job" do
      WebBrowser.session.get("/jobs/99999/log.txt").status.should eq(404)
    end

    it "gives the same log through the api" do
      id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, log) VALUES (1, 'vm.create', 'succeeded', 'josh', 'one\ntwo\n')").last_insert_id
      body = WebBrowser.token("read").get("/api/v1/jobs/#{id}/log").json
      body["job_id"].as_i64.should eq(id)
      body["log"].as_s.should eq("one\ntwo\n")
    end
  end
end
