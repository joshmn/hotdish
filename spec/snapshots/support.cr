require "../web/support/http"
require "../../src/hotdish/fake_host/fake_host"
require "../../src/hotdish/snapshots"
require "../../src/hotdish/web/controllers/snapshots_controller"

module SnapshotSpec
  FIRST  = "hd-20261201T120000Z"
  SECOND = "hd-20261201T130000Z"

  def self.setup(scale : Float64 = 0.0) : Hotdish::FakeHost
    WebHttp.setup
    host = Hotdish::FakeHost.new(1_i64, "local", scale, 3)
    Hotdish::Hosts.clear
    Hotdish::Hosts.register(host)
    Hotdish::Snapshots::Service.sync_wait = 10.seconds
    host
  end

  def self.sampled(name : String, state : Hotdish::HostTypes::DomainState) : Nil
    WebSpec.sample_vm(WebSpec.domain_stats(name, state))
  end

  def self.audit(action : String, result : String = "ok") : Int64
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ? AND result = ?", action, result).as(Int64)
  end

  def self.job_status(job_id : Int64) : String
    Hotdish::Jobs.find(job_id).not_nil!.status
  end
end
