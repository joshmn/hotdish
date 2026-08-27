require "../web/support/http"
require "../../src/hotdish/fake_host/fake_host"
require "../../src/hotdish/snapshots"
require "../../src/hotdish/web/routes/snapshots"

Hotdish::Web::Routes::Snapshots.draw

module SnapshotSpec
  FIRST  = "hd-20261201T120000Z"
  SECOND = "hd-20261201T130000Z"

  def self.setup(scale : Float64 = 0.0) : Hotdish::FakeHost
    WebHttp.setup
    host = Hotdish::FakeHost.new(1_i64, "local", scale, 3)
    Hotdish::Hosts.clear
    Hotdish::Hosts.register(host)
    Hotdish::Snapshots::Service.sync_wait = 10.seconds
    Hotdish::Monitoring.vm_stats.clear
    host
  end

  def self.sampled(name : String, state : Hotdish::HostTypes::DomainState) : Nil
    Hotdish::Monitoring.vm_stats[name] = WebSpec.domain_stats(name, state)
  end

  def self.audit(action : String, result : String = "ok") : Int64
    Hotdish.db.reader.scalar("SELECT COUNT(*) FROM audit_log WHERE action = ? AND result = ?", action, result).as(Int64)
  end

  def self.job_status(job_id : Int64) : String
    Hotdish::Jobs.find(job_id).not_nil!.status
  end
end

module Hotdish
  module Monitoring
    module Alerts
      class_getter raised = {} of {String, String} => String

      def self.fire(rule_key : String, subject : String, message : String, host_id : Int64? = nil) : Nil
        @@raised[{rule_key, subject}] = message
      end

      def self.resolve(rule_key : String, subject : String) : Nil
        @@raised.delete({rule_key, subject})
      end
    end
  end
end
