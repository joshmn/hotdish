require "./support/http"

private def cap(total_mb : Int64 = 32768_i64, allocated_mb : Int64 = 0_i64, cpus : Int32 = 8, vcpus : Int32 = 0, disk_total : Int64 = 1000_i64 * 1024 * 1024 * 1024, virtual : Int64 = 0_i64) : Hotdish::HostTypes::Capacity
  Hotdish::HostTypes::Capacity.new("/var/lib/hotdish/host", disk_total, disk_total // 2, virtual, total_mb, allocated_mb, cpus, vcpus, 100_i64 * 1024 * 1024 * 1024)
end

private def second_host : VMSpec::StubHost
  host = VMSpec::StubHost.new(2_i64, "pv2", 65536_i64, 0_i64)
  Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (2, 'pv2', 'remote', 'online')")
  Hotdish::Hosts.register(host)
  VMSpec.seed_pool(2_i64, "10.0.1.0/28", "10.0.1.1")
  host
end

private def placement(query : String = "vcpus=2&ram=4G&disk=40G") : JSON::Any
  reply = WebBrowser.session.get("/api/v1/vms/placement?#{query}")
  reply.status.should eq(200)
  reply.json
end

private def host_entry(body : JSON::Any, id : Int64) : JSON::Any
  body["hosts"].as_a.find! { |entry| entry["id"].as_i64 == id }
end

describe "GET /api/v1/vms/placement" do
  before_each do
    WebHttp.setup
  end

  it "says so for a host with no cached sample and picks nobody" do
    body = placement
    entry = host_entry(body, 1_i64)
    entry["state"].as_s.should eq("no_sample")
    entry["fits"].as_bool.should be_false
    entry["selectable"].as_bool.should be_true
    entry["reason"].as_s.should contain("No capacity check yet")
    entry["free"].raw.should be_nil
    body["pick"].raw.should be_nil
  end

  it "reads the sampled cache, not the host, and returns free room and shares" do
    Hotdish::Monitoring.store.store_capacity(1_i64, cap(allocated_mb: 8192_i64, vcpus: 4, virtual: 100_i64 * 1024 * 1024 * 1024), Time.utc.to_unix)
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).capacity_value = cap(total_mb: 1024_i64)
    body = placement
    entry = host_entry(body, 1_i64)
    entry["fits"].as_bool.should be_true
    entry["state"].as_s.should eq("ok")
    entry["reason"].raw.should be_nil
    entry["stale"].as_bool.should be_false
    entry["free"]["vcpus"].as_i64.should eq(28)
    entry["free"]["ram_mb"].as_i64.should eq(32768 - 2048 - 8192)
    entry["free"]["disk_gb"].as_i64.should eq(1250)
    entry["left"]["ram_mb"].as_i64.should eq(32768 - 2048 - 8192 - 4096)
    entry["now"]["ram_pct"].as_f.should eq((8192.0 * 100 / 30720).round(1))
    entry["after"]["ram_pct"].as_f.should eq((12288.0 * 100 / 30720).round(1))
    entry["after"]["vcpu_pct"].as_f.should be > entry["now"]["vcpu_pct"].as_f
    entry["summary"].as_s.should eq("28 vCPU, 22 GB memory, 1.2 TB disk free")
    body["pick"].as_i64.should eq(1)
  end

  it "keeps using a stale sample but says how old it is" do
    Hotdish::Monitoring.store.store_capacity(1_i64, cap, Time.utc.to_unix - 1200)
    entry = host_entry(placement, 1_i64)
    entry["stale"].as_bool.should be_true
    entry["note"].as_s.should eq("Last checked 20 min ago")
    entry["fits"].as_bool.should be_true
    entry["checked_at"].as_i64.should be < Time.utc.to_unix - 1000
  end

  it "explains why a host doesn't fit in short terms" do
    Hotdish::Monitoring.store.store_capacity(1_i64, cap(disk_total: 100_i64 * 1024 * 1024 * 1024, virtual: 100_i64 * 1024 * 1024 * 1024), Time.utc.to_unix)
    body = placement("vcpus=2&ram=4G&disk=80G")
    entry = host_entry(body, 1_i64)
    entry["fits"].as_bool.should be_false
    entry["reason"].as_s.should eq("35 GB disk free, not enough for 80 GB")
    entry["selectable"].as_bool.should be_true
    body["pick"].raw.should be_nil
  end

  it "picks the host with the most free memory and explains the others" do
    second_host
    third = VMSpec::StubHost.new(3_i64, "pv3", 65536_i64, 0_i64)
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (3, 'pv3', 'remote', 'offline')")
    Hotdish::Hosts.register(third)
    third.is_online = false
    Hotdish::Monitoring.store.store_capacity(1_i64, cap(allocated_mb: 4096_i64), Time.utc.to_unix)
    Hotdish::Monitoring.store.store_capacity(2_i64, cap(total_mb: 65536_i64), Time.utc.to_unix)
    body = placement
    body["pick"].as_i64.should eq(2)
    host_entry(body, 2_i64)["fits"].as_bool.should be_true
    offline = host_entry(body, 3_i64)
    offline["state"].as_s.should eq("offline")
    offline["selectable"].as_bool.should be_false
    offline["reason"].as_s.should eq("Offline")
    Hotdish::VMs::Intake.set(2_i64, false, VMSpec.actor)
    closed = placement
    closed["pick"].as_i64.should eq(1)
    host_entry(closed, 2_i64)["reason"].as_s.should eq("Not taking new VMs")
    host_entry(closed, 2_i64)["selectable"].as_bool.should be_false
  end

  it "reports hosts with no address for the setup and pins the host of a private network" do
    second_host
    Hotdish::Monitoring.store.store_capacity(1_i64, cap, Time.utc.to_unix)
    Hotdish::Monitoring.store.store_capacity(2_i64, cap, Time.utc.to_unix)
    wanted = placement("vcpus=2&ram=4G&disk=40G&address=10.0.1.5")
    host_entry(wanted, 1_i64)["state"].as_s.should eq("no_address")
    host_entry(wanted, 1_i64)["reason"].as_s.should eq("10.0.1.5 isn't in this host's IP pool")
    wanted["pick"].as_i64.should eq(2)
    network = Hotdish::PrivateNetworks::Repo.insert(2_i64, "backend")
    pinned = placement("vcpus=2&ram=4G&disk=40G&private_network_ids%5B%5D=#{network.id}")
    host_entry(pinned, 1_i64)["state"].as_s.should eq("pinned")
    host_entry(pinned, 1_i64)["reason"].as_s.should eq("The private network you picked is on pv2")
    pinned["pick"].as_i64.should eq(2)
  end

  it "refuses sizes it can't read and needs a login" do
    WebBrowser.session.get("/api/v1/vms/placement?vcpus=lots").status.should eq(422)
    WebBrowser.session.get("/api/v1/vms/placement?ram=big").status.should eq(422)
    WebBrowser.new.get("/api/v1/vms/placement?vcpus=2").status.should_not eq(200)
  end

  it "works with an API token" do
    Hotdish::Monitoring.store.store_capacity(1_i64, cap, Time.utc.to_unix)
    reply = WebBrowser.token.get("/api/v1/vms/placement")
    reply.status.should eq(200)
    reply.json["pick"].as_i64.should eq(1)
  end

  it "does not change what the create POST checks, which is still the live host" do
    Hotdish::Monitoring.store.store_capacity(1_i64, cap(total_mb: 65536_i64), Time.utc.to_unix)
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).capacity_value = cap(total_mb: 4096_i64)
    reply = WebBrowser.session.post("/vms", {"name" => "web01", "vcpus" => "2", "ram" => "8G", "disk" => "40G"})
    reply.status.should eq(409)
    reply.body.should contain("enough RAM")
  end
end

describe "the new VM page with more than one host" do
  before_each do
    WebHttp.setup
  end

  it "renders the host rows from the cache and embeds the placement for the script" do
    second_host
    Hotdish::Monitoring.store.store_capacity(1_i64, cap(allocated_mb: 4096_i64), Time.utc.to_unix)
    Hotdish::Monitoring.store.store_capacity(2_i64, cap(total_mb: 65536_i64), Time.utc.to_unix - 900)
    html = WebBrowser.session.get("/vms/new").body
    html.should contain("goes to pv2, the one with the most room")
    html.should contain(%(<span data-after-host>pv2</span> after this VM))
    html.should contain("Last checked 15 min ago")
    html.should contain(%(data-review="host">pv2, best fit</dd>))
    html.should contain(%(data-placement-url="/api/v1/vms/placement"))
    html.should contain(%(data-placement="{&quot;hosts&quot;))
    html.should contain(%(<script src="/assets/js/new_vm.js))
  end

  it "keeps the host the person picked after a refused create" do
    second_host.capacity_value = cap(total_mb: 4096_i64)
    Hotdish::Monitoring.store.store_capacity(1_i64, cap, Time.utc.to_unix)
    Hotdish::Monitoring.store.store_capacity(2_i64, cap(total_mb: 4096_i64), Time.utc.to_unix)
    reply = WebBrowser.session.post("/vms", {"name" => "web01", "vcpus" => "2", "ram" => "8G", "disk" => "40G", "host_id" => "2"})
    reply.status.should eq(409)
    reply.body.should match(/id="vm_host_2" value="2"[^>]* checked/)
    reply.body.should contain("2 GB memory free, not enough for 8 GB")
  end
end
