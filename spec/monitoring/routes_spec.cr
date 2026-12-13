require "./support/helpers"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/controllers/monitoring_controller"

record RouteResponse, status : Int32, body : String, location : String?

private def call_route(method : String, path : String, form : String? = nil) : RouteResponse
  io = IO::Memory.new
  headers = HTTP::Headers.new
  headers["Content-Type"] = "application/x-www-form-urlencoded" if form
  request = HTTP::Request.new(method, path, headers, form)
  response = HTTP::Server::Response.new(io)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Auth::Identity.new(1_i64, "tester", 1_i64, "csrf-token", true)
  request.route.call(context)
  response.print(context.content)
  response.close
  io.rewind
  parsed = HTTP::Client::Response.from_io(io)
  RouteResponse.new(parsed.status_code, parsed.body, parsed.headers["Location"]?)
end

describe Hotdish::Web::Controllers::MonitoringController do
  clock = MonitoringSpec::TestClock.new
  sink = MonitoringSpec::Sink.new

  before_each do
    clock = MonitoringSpec::TestClock.new
    sink = MonitoringSpec::Sink.new
    MonitoringSpec.reset(clock, sink)
  end

  describe "GET /api/v1/metrics" do
    it "returns points for a host" do
      Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", clock.now - 600)
      response = call_route("GET", "/api/v1/metrics?host_id=1&subject=host&metric=cpu&range=24h")
      response.status.should eq 200
      JSON.parse(response.body)["points"].as_a.size.should eq 1
      body = JSON.parse(response.body)
      body["step"].as_i.should eq 60
      body["source"].as_s.should eq "1m"
      body["from"].as_i64.should eq clock.now - 86400
      body["to"].as_i64.should eq clock.now
    end

    it "accepts every preset range" do
      Hotdish::Monitoring::Period.keys.each do |key|
        response = call_route("GET", "/api/v1/metrics?host_id=1&subject=host&metric=cpu&range=#{key}")
        response.status.should eq 200
        JSON.parse(response.body)["to"].as_i64.should eq clock.now
      end
    end

    it "returns a custom range with the end clamped to now" do
      Hotdish.db.writer.exec("INSERT INTO metrics_1m VALUES (1, 'host', 'cpu', ?, 5.0, 9.0)", clock.now - 3 * 86400)
      response = call_route("GET", "/api/v1/metrics?host_id=1&subject=host&metric=cpu&from=#{clock.now - 3 * 86400 - 600}&to=#{clock.now + 900}&range=bogus")
      response.status.should eq 200
      body = JSON.parse(response.body)
      body["points"].as_a.size.should eq 1
      body["source"].as_s.should eq "1m"
      body["step"].as_i.should eq 60
      body["to"].as_i64.should eq clock.now
    end

    it "rejects a bad custom range" do
      base = "/api/v1/metrics?host_id=1&subject=host&metric=cpu"
      {
        "&from=abc&to=5"                                               => "from and to have to be unix timestamps in seconds",
        "&from=#{clock.now - 60}"                                      => "from and to have to be unix timestamps in seconds",
        "&from=#{clock.now - 60}&to=#{clock.now - 120}"                => "the end has to be after the start",
        "&from=#{clock.now + 60}&to=#{clock.now + 120}"                => "the start can't be in the future",
        "&from=#{clock.now - 30}&to=#{clock.now}"                      => "a custom range has to be at least a minute long",
        "&from=#{clock.now - 100 * 86400}&to=#{clock.now}"             => "a custom range can't be longer than 90 days",
        "&from=#{clock.now - 91 * 86400}&to=#{clock.now - 90 * 86400}" => "history only goes back 90 days",
      }.each do |query, error|
        response = call_route("GET", base + query)
        response.status.should eq 400
        JSON.parse(response.body)["error"].as_s.should eq error
      end
    end

    it "validates its parameters" do
      call_route("GET", "/api/v1/metrics?metric=cpu").status.should eq 400
      call_route("GET", "/api/v1/metrics?host_id=1&metric=bogus").status.should eq 400
      call_route("GET", "/api/v1/metrics?host_id=1&metric=load1&subject=vm:web01").status.should eq 400
      call_route("GET", "/api/v1/metrics?host_id=1&metric=cpu&range=5d").status.should eq 400
      call_route("GET", "/api/v1/metrics?host_id=1&metric=cpu&subject=bad%20subject").status.should eq 400
      JSON.parse(call_route("GET", "/api/v1/metrics?host_id=1&metric=bogus").body)["error"].as_s.should eq "unknown metric"
      JSON.parse(call_route("GET", "/api/v1/metrics?host_id=1&metric=cpu&range=5d").body)["error"].as_s.should eq "range must be 5m, 15m, 30m, 1h, 3h, 6h, 12h, 24h, 3d, 7d, 14d, 30d or 90d"
    end

    it "serves temperature sensors as host metrics only" do
      Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats(temperatures: [Hotdish::HostTypes::Temperature.new("coretemp Package id 0", 51.5)]), clock.now)
      response = call_route("GET", "/api/v1/metrics?host_id=1&metric=#{URI.encode_www_form("temp:coretemp Package id 0")}&range=5m")
      response.status.should eq 200
      JSON.parse(response.body)["points"].as_a.map(&.[1].as_f).should eq([51.5])
      call_route("GET", "/api/v1/metrics?host_id=1&metric=temp%3Anope&range=5m").status.should eq 200
      call_route("GET", "/api/v1/metrics?host_id=1&metric=temphot%3Acoretemp&range=5m").status.should eq 200
      call_route("GET", "/api/v1/metrics?host_id=1&metric=tempx&range=5m").status.should eq 400
      call_route("GET", "/api/v1/metrics?subject=vm:web01&host_id=1&metric=temp%3Acpu&range=5m").status.should eq 400
    end

    it "uses the vm's host and answers 404 for an unknown vm" do
      MonitoringSpec.insert_vm("web01")
      call_route("GET", "/api/v1/metrics?subject=vm:web01&metric=cpu&range=1h").status.should eq 200
      response = call_route("GET", "/api/v1/metrics?subject=vm:ghost&metric=cpu&host_id=1&range=1h")
      response.status.should eq 404
      JSON.parse(response.body)["error"].as_s.should eq "no VM with that name"
    end
  end

  describe "alerts api" do
    it "lists firing alerts" do
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
      body = JSON.parse(call_route("GET", "/api/v1/alerts").body)
      body["alerts"].as_a.size.should eq 1
      call_route("GET", "/api/v1/alerts?status=bogus").status.should eq 400
    end

    it "acknowledges, then conflicts on a resolved alert, and 404s on an unknown one" do
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "down")
      id = Hotdish::Monitoring::Alerts.firing[0].id
      ok = call_route("POST", "/api/v1/alerts/#{id}/ack")
      ok.status.should eq 200
      JSON.parse(ok.body)["alert"]["acknowledged_by"].as_s.should eq "tester"
      Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web01")
      call_route("POST", "/api/v1/alerts/#{id}/ack").status.should eq 409
      call_route("POST", "/api/v1/alerts/9999/ack").status.should eq 404
      call_route("POST", "/api/v1/alerts/abc/ack").status.should eq 404
    end

    it "returns the latest host stats or 404" do
      call_route("GET", "/api/v1/host/1/stats").status.should eq 404
      Hotdish::Monitoring.store.record_host(1_i64, MonitoringSpec.host_stats(cpu: 12.0), clock.now)
      response = call_route("GET", "/api/v1/host/1/stats")
      response.status.should eq 200
      JSON.parse(response.body)["cpu_percent"].as_f.should eq 12.0
    end
  end

  describe "POST /monitoring/rules" do
    it "saves changed rules and audits them" do
      response = call_route("POST", "/monitoring/rules", "threshold_host_disk=90&duration_host_ram=600&enabled_host_disk=1&enabled_host_ram=1")
      response.status.should eq 302
      Hotdish::Monitoring::Rules.find("host_disk").not_nil!.threshold.should eq 90.0
      Hotdish::Monitoring::Rules.find("host_ram").not_nil!.duration_seconds.should eq 600
      Hotdish::Monitoring::Rules.find("host_disk").not_nil!.enabled.should be_true
      Hotdish::Monitoring::Rules.find("smart_failure").not_nil!.enabled.should be_false
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'alert_rule.update'", as: Int64).should be > 0
    end

    it "re-renders with an error for a bad number and saves nothing" do
      response = call_route("POST", "/monitoring/rules", "threshold_host_disk=abc&enabled_host_disk=1")
      response.status.should eq 200
      response.body.should contain "the threshold has to be a number"
      response.body.should contain %(value="abc")
      Hotdish::Monitoring::Rules.find("host_disk").not_nil!.threshold.should eq 85.0
    end

    it "saves none of the rules when a later one is refused" do
      response = call_route("POST", "/monitoring/rules", "threshold_host_disk=90&enabled_host_disk=1&duration_host_ram=7200&enabled_host_ram=1")
      response.body.should contain "3600"
      Hotdish::Monitoring::Rules.find("host_disk").not_nil!.threshold.should eq 85.0
      Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log WHERE action = 'alert_rule.update'", as: Int64).should eq 0
    end

    it "re-renders when a duration is out of range" do
      response = call_route("POST", "/monitoring/rules", "duration_host_ram=7200&enabled_host_ram=1")
      response.status.should eq 200
      response.body.should contain "3600"
      Hotdish::Monitoring::Rules.find("host_ram").not_nil!.duration_seconds.should eq 300
    end

    it "keeps the host offline threshold at 3 times the check-in time" do
      Hotdish::Settings.set("agent.heartbeat_seconds", "20")
      page = call_route("GET", "/monitoring/rules").body
      page.should contain "The lowest you can set is 60, 3 times how often hosts check in."
      response = call_route("POST", "/monitoring/rules", "threshold_host_offline=59")
      response.status.should eq 200
      response.body.should contain "has to be at least 60 seconds, 3 times how often hosts check in (every 20 seconds)"
      Hotdish::Monitoring::Rules.find("host_offline").not_nil!.threshold.should eq 120.0
      call_route("POST", "/monitoring/rules", "threshold_host_offline=60").status.should eq 302
      Hotdish::Monitoring::Rules.find("host_offline").not_nil!.threshold.should eq 60.0
    end
  end

  describe "pages" do
    it "renders every tab" do
      ["/monitoring", "/monitoring/rules", "/monitoring/channels", "/monitoring/checks"].each do |path|
        call_route("GET", path).status.should eq 200
      end
    end

    it "shows firing alerts, history, checks and channels with their actions" do
      vm_id = MonitoringSpec.insert_vm("web01")
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web01", "web01 is down")
      Hotdish::Monitoring::Alerts.fire("vm_stopped", "vm:web02", "web02 is down")
      Hotdish::Monitoring::Alerts.resolve("vm_stopped", "vm:web02")
      check = Hotdish::Monitoring::Checks.create(vm_id, "http", "http://10.0.0.5/up", 200, 60, MonitoringSpec.actor)
      channel = Hotdish::Monitoring::AlertChannels.create("ops", "slack", "https://hooks.example.com/x", MonitoringSpec.actor)
      alerts = call_route("GET", "/monitoring").body
      alerts.should contain("web01 is down")
      alerts.should contain(%(action="/monitoring/alerts/#{Hotdish::Monitoring::Alerts.firing[0].id}/ack"))
      alerts.should contain("web02 is down")
      checks = call_route("GET", "/monitoring/checks").body
      checks.should contain("http://10.0.0.5/up")
      checks.should contain(%(href="/monitoring/checks/#{check.id}/edit"))
      checks.should contain(%(action="/monitoring/checks/#{check.id}/toggle"))
      checks.should contain(%(name="kind" id="check_kind_http" value="http"))
      edit = call_route("GET", "/monitoring/checks/#{check.id}/edit").body
      edit.should contain(%(action="/monitoring/checks/#{check.id}/update"))
      edit.should contain(%(formaction="/monitoring/checks/#{check.id}/delete"))
      channels = call_route("GET", "/monitoring/channels").body
      channels.should contain("hooks.example.com")
      channels.should contain(%(action="/monitoring/channels/#{channel.id}/test"))
    end

    it "sends the old host tab to the host page charts" do
      response = call_route("GET", "/monitoring/host")
      response.status.should eq 302
      response.location.should eq "/hosts/1/charts"
      call_route("GET", "/monitoring/host?range=6h").location.should eq "/hosts/1/charts?range=6h"
      call_route("GET", "/monitoring/host?host=2&from=100&to=200").location.should eq "/hosts/2/charts?from=100&to=200"
    end
  end
end
