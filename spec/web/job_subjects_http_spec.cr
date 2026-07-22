require "./support/http"

private def run_scripts(browser : WebBrowser) : Hotdish::Jobs::Job
  rails = Hotdish::VMs::Scripts.create("rails", "echo hi", VMSpec.actor)
  reply = browser.post("/vms/web01/run-scripts", {"script_ids[]" => rails.id.to_s, "tab" => "run"})
  reply.status.should eq(302)
  VMSpec.wait_idle
  Hotdish::Jobs.recent(1).first
end

describe "jobs with subjects and source ips over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "keeps the ip of a signed in person on the job and shows what the job is about" do
    vm = WebHttp.vm("web01")
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).add_domain("web01")
    browser = WebBrowser.session
    browser.remote = "203.0.113.9"
    job = run_scripts(browser)
    job.source_ip.should eq("203.0.113.9")
    job.subject.should eq(Hotdish::Jobs::Subject.vm(vm.id, "web01"))
    Hotdish.db.reader.query_all("SELECT source_ip FROM audit_log WHERE action IN ('vm.run_scripts', 'vm.ran_scripts')", as: String?).should eq(["203.0.113.9", "203.0.113.9"])

    index = browser.get("/jobs").body
    index.should contain(%(href="/vms/web01">web01</a>))
    index.should contain("from 203.0.113.9")

    show = browser.get("/jobs/#{job.id}").body
    show.should contain("Target")
    show.should contain(%(href="/audit?ip=203.0.113.9"))

    history = browser.get("/vms/web01?tab=history").body
    history.should contain("/jobs/#{job.id}")
  end

  it "shows a plain label once the subject is gone" do
    vm = WebHttp.vm("web01")
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).add_domain("web01")
    browser = WebBrowser.session
    job = run_scripts(browser)
    Hotdish.db.writer.exec("DELETE FROM vms WHERE id = ?", vm.id)
    index = browser.get("/jobs").body
    index.should_not contain(%(href="/vms/web01"))
    index.should contain("web01")
    browser.get("/jobs/#{job.id}").status.should eq(200)
  end

  it "filters the jobs api by subject and includes the subject and ip" do
    vm = WebHttp.vm("web01")
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).add_domain("web01")
    session = WebBrowser.session
    session.remote = "198.51.100.4"
    job = run_scripts(session)
    other = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: "system") { |_| }
    VMSpec.wait_idle

    api = WebBrowser.token("read")
    listed = api.get("/api/v1/jobs?subject_type=vm&subject_id=#{vm.id}").json["jobs"].as_a
    listed.map(&.["id"].as_i64).should eq([job.id])
    listed.first["subject"].should eq(JSON.parse(%({"type":"vm","id":#{vm.id},"label":"web01"})))
    listed.first["source_ip"].should eq("198.51.100.4")

    hosts = api.get("/api/v1/jobs?subject_type=host").json["jobs"].as_a
    hosts.map(&.["id"].as_i64).should eq([other])

    one = api.get("/api/v1/jobs/#{job.id}").json["job"]
    one["subject"]["type"].should eq("vm")
    one["source_ip"].should eq("198.51.100.4")
    one["log"].as_s.should_not be_empty

    api.get("/api/v1/jobs?subject_id=abc").status.should eq(422)
  end

  it "records the token name and ip when a token starts a job, and remembers where the token was last used" do
    WebHttp.vm("web01")
    Hotdish::Hosts.get?(1_i64).as(VMSpec::StubHost).add_domain("web01")
    api = WebBrowser.token("full")
    api.remote = "192.0.2.50"
    rails = Hotdish::VMs::Scripts.create("rails", "echo hi", VMSpec.actor)
    reply = api.post_json("/api/v1/vms/web01/run-scripts", {script_ids: [rails.id]}.to_json)
    reply.status.should be < 300
    VMSpec.wait_idle
    job = Hotdish::Jobs.recent(1).first
    job.source_ip.should eq("192.0.2.50")
    job.token_name.should_not be_nil
    Hotdish.db.reader.query_one("SELECT last_used_ip FROM api_tokens ORDER BY id DESC LIMIT 1", as: String?).should eq("192.0.2.50")
  end
end
