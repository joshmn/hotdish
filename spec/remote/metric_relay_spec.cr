require "./rigs"
require "../../src/hotdish/remote/agent/metric_relay"

describe Hotdish::Remote::Agent::MetricRelay do
  it "relays a report over the private socket only while the VM belongs to this agent" do
    rig = LoopRig.new
    rig.start
    rig.settle
    vm = SpecSupport.add_vm(rig.host_id, "worker")
    secret = Hotdish::Monitoring::Custom.issue("vm/#{vm}", "jobs", Hotdish::Audit::Actor.system)
    dir = SpecSupport.tmpdir
    server = Hotdish::Remote::Agent::MetricRelay.start(rig.agent.client, dir).should_not be_nil
    path = File.join(dir, "report.sock")
    File.info(path).permissions.value.should eq(0o600)
    headers = HTTP::Headers{"Authorization" => "Bearer #{secret}", "Content-Type" => "application/json"}
    send_report = -> do
      UNIXSocket.open(path) do |socket|
        HTTP::Client.new(socket, "localhost").post("/report", headers, %({"depth":3})).status_code
      end
    end
    send_report.call.should eq(202)
    Hotdish.db.writer.exec("UPDATE vms SET host_id=? WHERE id=?", SpecSupport.add_remote_host("other"), vm)
    send_report.call.should eq(403)
    Hotdish.db.reader.query_all("SELECT via FROM metric_reports", as: String).should eq(["Agent relay"])
  ensure
    server.try(&.close)
    rig.try(&.session).try(&.close)
  end
end
