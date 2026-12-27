require "./support/http"

describe Hotdish::Monitoring::Custom do
  it "issues a machine-only key once, accepts a report and revokes it with confirmation" do
    WebHttp.setup
    vm = WebHttp.vm
    browser = WebBrowser.session
    path = "/monitoring/custom/vm/#{vm.id}"
    push = "/api/v1/metrics/push"
    browser.post_json("#{path}/key", %({"name":"jobs"}), false).status.should eq(403)
    key = browser.post_json("#{path}/key", %({"name":"jobs"})).json["secret"].as_s
    reporter = WebBrowser.new
    reporter.bearer = key
    reporter.get("/api/v1/alerts").status.should eq(401)
    browser.post_json(push, %({"depth":8})).status.should eq(401)
    reporter.post_json(push, %({"depth":8,"balance":-2.5})).status.should eq(202)
    page = browser.get("#{path}/data")
    page.body.should_not contain(key)
    page.json["charts"].as_a.size.should eq(2)
    browser.get("/monitoring/custom/host/1/data").json["streams"].as_a.should be_empty
    metric = page.json["streams"][1]["id"].as_i64
    browser.get("/monitoring/custom/points/#{metric}?range=1h").json["points"][0][1].as_f.should eq(-2.5)
    id = page.json["keys"][0]["id"].as_i64
    browser.post_json("#{path}/revoke", {id: id, confirm: "wrong"}.to_json).status.should eq(422)
    browser.post_json("#{path}/revoke", {id: id, confirm: "jobs"}.to_json).status.should eq(200)
    reporter.post_json(push, %({"depth":9})).status.should eq(401)
  end

  it "rejects a batch atomically and preserves dimensional counter history across a reset" do
    WebHttp.setup
    source = "host/1"
    api = Hotdish::Monitoring::Custom
    key = api.authenticate(api.issue(source, "worker", Hotdish::Audit::Actor.system)).should_not be_nil
    now = Hotdish::Monitoring.now_unix
    invalid = JSON.parse(%({"readings":[{"metric":"depth","value":8},{"metric":"online","type":"boolean","value":2}]})).as_h
    api.ingest(key, invalid, 100_i64).status.should eq(422)
    Hotdish.db.reader.scalar("SELECT count(*) FROM metric_streams").should eq(0)
    [10, 70, 30].each_with_index do |value, i|
      body = {at: now - 120 + i * 60, readings: [{metric: "jobs", dimensions: {queue: "mail"}, type: "counter", value: value}]}.to_json
      api.ingest(key, JSON.parse(body).as_h, body.bytesize.to_i64).status.should eq(202)
    end
    id = Hotdish.db.reader.query_one("SELECT id FROM metric_streams WHERE name='jobs{queue=mail}'", as: Int64)
    period = Hotdish::Monitoring::Period.preset("1h", now)
    api.series(id, period).should_not(be_nil).points.map(&.[1]).should eq([1.0, 0.5])
  end

  it "enforces limits across keys, fires missing reports and keeps readings when deleting a chart" do
    WebHttp.setup
    browser = WebBrowser.session
    path = "/monitoring/custom/host/1"
    browser.post_json("#{path}/key", %({"name":"one"}))
    browser.post_json("#{path}/limits", %({"count":1,"rpm":1,"kib":16,"days":7})).status.should eq(200)
    reporter = WebBrowser.new
    reporter.bearer = browser.post_json("#{path}/key", %({"name":"two"})).json["secret"].as_s
    reporter.post_json("/api/v1/metrics/push", %({"a":1,"b":2})).status.should eq(422)
    reporter.post_json("/api/v1/metrics/push", %({"a":1})).status.should eq(202)
    reporter.bearer = browser.post_json("#{path}/key", %({"name":"three"})).json["secret"].as_s
    reporter.post_json("/api/v1/metrics/push", %({"a":2})).status.should eq(429)
    data = browser.get("#{path}/data").json
    chart = data["charts"][0]
    browser.post_json("#{path}/delete-chart", {id: chart["id"], confirm: chart["config"]["title"]}.to_json).status.should eq(200)
    stream = data["streams"][0]["id"].as_i64
    browser.post_json("#{path}/alert", {stream: stream, condition: "missing", duration: 5, threshold: 0, enabled: true}.to_json).status.should eq(200)
    Hotdish::Monitoring::Custom.evaluate(Hotdish::Monitoring.now_unix + 301)
    Hotdish::Monitoring::Alerts.firing_for("custom_metric").size.should eq(1)
    Hotdish.db.reader.scalar("SELECT count(*) FROM metric_samples").should eq(1)
  end
end
