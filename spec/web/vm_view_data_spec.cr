require "./support/http"
require "./support/query_tracking"

private def vm_settings_view(vm : Hotdish::VMs::VM, section : String) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, "settings")
  page.section = section
  page.host_name = "local"
  page.state = "running"
  page
end

describe Hotdish::Web::Presenters::VMDetails do
  it "renders prepared resource limits without reading later database changes" do
    WebHttp.setup
    vm = WebHttp.vm
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 50))
    page = vm_settings_view(vm, "resources")
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    Hotdish::VMs::Limits.save(vm.id, Hotdish::HostTypes::VmLimits.new(disk_read_mbps: 90))

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    html.should contain("Disk reads up to 50 MB/s.")
    html.should_not contain("Disk reads up to 90 MB/s.")
    html.should contain(%(name="disk_read_mbps" type="number" min="0" max="100000" step="1" value="50"))
  end

  it "renders prepared password status after the stored password changes" do
    WebHttp.setup
    vm = WebHttp.vm
    Hotdish::VMs::Passwords.record(vm.id, "set", true)
    page = vm_settings_view(vm, "access")
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    Hotdish::VMs::Passwords.forget(vm.id)

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    html.should contain("Password last set on")
    html.should contain("SSH takes it too")
  end

  it "renders and escapes the prepared creation defaults" do
    WebHttp.setup
    vm = WebHttp.vm
    values = {"version" => "<old>", "vm.username" => "<login>"}
    Hotdish.db.writer.exec("UPDATE vms SET created_with = ? WHERE id = ?", values.to_json, vm.id)
    page = vm_settings_view(vm, "details")
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    Hotdish.db.writer.exec("UPDATE vms SET created_with = NULL WHERE id = ?", vm.id)

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    html.should contain("Hot Dish &lt;old&gt;")
    html.should contain("&lt;login&gt;")
    html.should_not contain("<login>")
  end

  it "keeps DNS eligibility from the prepared operating system" do
    WebHttp.setup
    vm = WebHttp.vm
    page = Hotdish::Web::Presenters::VmPage.new(vm, "network")
    page.host_name = "local"
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    details.manual_network.should be_false
    Hotdish.db.writer.exec("UPDATE images SET name = 'unrecognized-image', family = 'other', version = 'unknown' WHERE id = ?", vm.image_id)

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    details.manual_network.should be_false
    html.should contain("IPv6")
  end

  it "keeps an ISO installation notice from the prepared record" do
    WebHttp.setup
    vm = WebHttp.vm
    Hotdish.db.writer.exec("INSERT INTO vm_iso_installs (vm_id, iso_id, iso_name, firmware, windows, tpm, osinfo) VALUES (?, NULL, 'installer.iso', 'uefi', 0, 0, 'linux')", vm.id)
    page = Hotdish::Web::Presenters::VmPage.new(vm)
    page.host_name = "local"
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    Hotdish.db.writer.exec("DELETE FROM vm_iso_installs WHERE vm_id = ?", vm.id)

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    html.should contain("Installed from an ISO")
    html.should contain("installer.iso")
  end
  it "renders setup logs without looking up job lines again" do
    WebHttp.setup
    {"provisioning", "failed"}.each do |status|
      vm = WebSpec.vm(status: status, locked: true)
      page = Hotdish::Web::Presenters::VmPage.new(vm)
      job = WebSpec.job(status: status == "failed" ? "failed" : "running", log: "<setup output>", error: "setup failed")
      if status == "failed"
        page.failed_job = job
      else
        page.active_job = job
      end
      details = Hotdish::Web::Presenters::VMDetails.new(page)

      html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
      html.should contain("&lt;setup output&gt;")
    end
  end

  it "keeps the full backup interval resolved before the protection form renders" do
    WebHttp.setup
    vm = WebHttp.vm
    Hotdish::Settings.set("backup.full_every_days", "7")
    page = Hotdish::Web::Presenters::VmPage.new(vm, "protect")
    page.host_name = "local"
    page.backups_tab = Hotdish::Web::Presenters::BackupsPresenter::Tab.new(
      vm, Hotdish::Web::Presenters::BackupsPresenter::Readiness.new(false, false, false),
      [] of Hotdish::Web::Presenters::BackupsPresenter::Item, Hotdish::Backups::Schedule.default(vm.id), nil, nil,
      [] of Hotdish::Web::Presenters::BackupsPresenter::HostChoice, 1_i64, [] of Hotdish::Web::Presenters::BackupsPresenter::FreeIp, false, "web01-restored"
    )
    details = Hotdish::Web::Presenters::VMDetails.new(page)
    Hotdish::Settings.set("backup.full_every_days", "30")

    html = WebSpec.without_queries { WebSpec.render_vm_show(page, details) }
    html.should contain(%(name="full_every_days" type="number" min="0" max="90" value="7"))
    details.protection.not_nil!.full_every.should eq(7)
  end
end
