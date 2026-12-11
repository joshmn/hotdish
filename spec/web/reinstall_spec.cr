require "./support/http"

private def settings_page(vm : Hotdish::VMs::VM) : Hotdish::Web::Presenters::VmPage
  page = Hotdish::Web::Presenters::VmPage.new(vm, "settings")
  page.section = "manage"
  page.host_name = "local"
  page.image_name = "ubuntu-24.04"
  page.state = "running"
  page
end

private def reinstall_fields(pairs : Hash(String, String | Array(String))) : Hotdish::Web::Params::Fields
  result = Hotdish::Web::Params::Fields.new
  pairs.each { |key, value| result[key] = value }
  result
end

private def created_vm(host : VMSpec::StubHost, script_ids : Array(Int64) = [] of Int64) : Hotdish::VMs::VM
  vm, _ = Hotdish::VMs::Service.create(VMSpec.params("web01", protect: false, script_ids: script_ids), VMSpec.actor)
  VMSpec.wait_idle
  host.provisioned.clear
  Hotdish::VMs::Repo.find!(vm.id)
end

describe "vm reinstall params" do
  it "keeps the current choices when nothing about them was sent" do
    params = Hotdish::Web::Params.reinstall(reinstall_fields({"confirm_name" => "web01"} of String => String | Array(String)))
    params.image_id.should be_nil
    params.script_ids.should be_nil
    params.baseline.should be_nil
    params.ssh_key_ids.should be_nil
  end

  it "reads an empty script list and no keys from the form" do
    fields = Hotdish::Web::Params.from_form(HTTP::Params.parse("image_id=1&scripts_sent=1&ssh_keys_sent=1&baseline=false&confirm_name=web01"))
    params = Hotdish::Web::Params.reinstall(fields)
    params.image_id.should eq(1)
    params.script_ids.should eq([] of Int64)
    params.ssh_key_ids.should eq([] of Int64)
    params.baseline.should be_false
  end

  it "reads checked scripts, keys and the baseline switch" do
    fields = Hotdish::Web::Params.from_form(HTTP::Params.parse("scripts_sent=1&script_ids[]=3&script_ids[]=4&ssh_keys_sent=1&ssh_key_ids[]=2&baseline=false&baseline=true"))
    params = Hotdish::Web::Params.reinstall(fields)
    params.script_ids.should eq([3_i64, 4_i64])
    params.ssh_key_ids.should eq([2_i64])
    params.baseline.should be_true
    params.delete_disks.should be_false
  end

  it "reads the delete extra disks box" do
    fields = Hotdish::Web::Params.from_form(HTTP::Params.parse("delete_disks=true&confirm_name=web01"))
    Hotdish::Web::Params.reinstall(fields).delete_disks.should be_true
  end
end

describe "vm reinstall view" do
  it "shows a disabled button and no form while protected" do
    html = WebSpec.render_vm_show(settings_page(WebSpec.vm))
    html.should contain(%(type="button" disabled>Reinstall))
    html.should_not contain(%(action="/vms/web01/reinstall"))
  end

  it "renders the reinstall modal with the current image, scripts and every key checked" do
    WebHttp.setup
    rails = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    redis = Hotdish::VMs::Scripts.create("redis", "echo redis", VMSpec.actor)
    page = settings_page(WebSpec.vm(locked: false))
    page.images = Hotdish::VMs::Images.enabled
    page.saved_scripts = [rails, redis]
    page.script_ids = [redis.id]
    page.ssh_keys = [WebSpec.key]
    html = WebSpec.render_vm_show(page)
    html.should contain(%(action="/vms/web01/reinstall" data-confirm-name="web01"))
    html.should contain(%(id="modal_reinstall_vm"))
    html.should contain(%(id="reinstall_os" name="os"))
    html.should contain(%(<option value="ubuntu-24.04" selected>Ubuntu 24.04 LTS</option>))
    html.should contain(%(name="scripts_sent" value="1"))
    html.should contain(%(id="reinstall_script_#{rails.id}" name="script_ids[]" value="#{rails.id}">))
    html.should contain(%(id="reinstall_script_#{redis.id}" name="script_ids[]" value="#{redis.id}" checked>))
    html.should contain(%(name="ssh_key_ids[]" value="1" checked>))
    html.should contain(%(id="reinstall_confirm" name="confirm_name"))
    html.scan(/<form [^>]*method="post"/).size.should eq(html.scan(/name="_csrf"/).size)
    html.should_not contain(%(name="delete_disks"))
  end

  it "offers to delete the extra disks, unticked, when the VM has some" do
    WebHttp.setup
    vm = WebHttp.vm("web01", locked: false)
    Hotdish.db.writer.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb) VALUES (?, 'data', 'vdb', 50)", vm.id)
    page = settings_page(vm)
    page.data_disks = Hotdish::VMs::Disks.list(vm.id)
    html = WebSpec.render_vm_show(page)
    html.should contain("Extra disks are kept and attached again in the same spots: data (50 GB).")
    html.should contain(%(<input class="form-check-input" type="checkbox" id="reinstall_delete_disks" name="delete_disks" value="true">))
    html.should contain("Also delete the extra disks")
  end
end

describe "vm reinstall over HTTP" do
  it "needs the typed name and answers 422 without it" do
    host = WebHttp.setup
    created_vm(host)
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/reinstall", %({"confirm_name": "nope"}))
    reply.status.should eq(422)
    host.provisioned.should be_empty
    Hotdish::VMs::Repo.find_by_name!("web01").status.should eq("ready")
  end

  it "answers 409 for a protected VM" do
    WebHttp.setup
    WebHttp.vm("web01", locked: true)
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/reinstall", %({"confirm_name": "web01"}))
    reply.status.should eq(409)
    Hotdish::VMs::Repo.find_by_name!("web01").status.should eq("ready")
  end

  it "reinstalls from the settings form and sends the browser to the VM page" do
    host = WebHttp.setup
    script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    vm = created_vm(host, [script.id])
    browser = WebBrowser.session
    reply = browser.post("/vms/web01/reinstall", {
      "image_id"      => "1",
      "scripts_sent"  => "1",
      "ssh_keys_sent" => "1",
      "baseline"      => "false",
      "confirm_name"  => "web01",
    })
    reply.status.should eq(302)
    reply.location.should eq("/vms/web01")
    VMSpec.wait_idle
    host.provisioned.size.should eq(1)
    host.provisioned.first.startup_scripts.should be_empty
    host.provisioned.first.network.mac.should eq(vm.mac)
    fresh = Hotdish::VMs::Repo.find!(vm.id)
    fresh.status.should eq("ready")
    fresh.baseline?.should be_false
    Hotdish::Jobs.recent(5, vm.id).first.kind.should eq("vm.reinstall")
  end

  it "takes a JSON body and keeps the current setup by default" do
    host = WebHttp.setup
    script = Hotdish::VMs::Scripts.create("rails", "echo rails", VMSpec.actor)
    created_vm(host, [script.id])
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/reinstall", %({"confirm_name": "web01"}))
    reply.status.should eq(202)
    reply.json["job_id"].as_i64.should be > 0
    VMSpec.wait_idle
    host.provisioned.first.startup_scripts.map(&.name).should eq(["Guest baseline", "rails"])
  end
end
