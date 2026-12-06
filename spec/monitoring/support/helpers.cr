require "http/server"
require "../../spec_helper"
require "./stub_host"
require "../../../src/hotdish/monitoring/monitoring"
require "../../../src/hotdish/mailer"

module MonitoringSpec
  BASE = 1_800_000_000_i64

  class TestClock
    property now : Int64

    def initialize(@now : Int64 = BASE)
    end

    def advance(seconds : Int) : Nil
      @now += seconds
    end

    def to_proc : Proc(Time)
      -> { Time.unix(@now) }
    end
  end

  class Sink
    getter notifications = [] of Hotdish::Monitoring::Notification
    property? succeed : Bool = true

    def to_proc : Proc(Hotdish::Monitoring::Notification, Nil)
      ->(notification : Hotdish::Monitoring::Notification) do
        @notifications << notification
        Hotdish::Monitoring::Notifier.finish(notification, @succeed)
        nil
      end
    end

    def kinds : Array(String)
      @notifications.map(&.kind)
    end
  end

  def self.reset(clock : TestClock, sink : Sink) : Nil
    Hotdish::Hosts.clear
    Hotdish::Monitoring.reset!
    Hotdish::Monitoring.clock = clock.to_proc
    Hotdish::Monitoring::Rollup.reset!
    Hotdish::Monitoring::DeadMan.reset!
    Hotdish::Monitoring::Notifier.reset!
    Hotdish::Monitoring::Engine.reset!
    Hotdish::Monitoring::Engine.clear_after = 1
    Hotdish::Monitoring::Notifier.sink = sink.to_proc
  end

  def self.pool(host_id : Int64, free : Int32) : Nil
    subnet = Hotdish.db.reader.query_one("SELECT id FROM subnets WHERE host_id = ? ORDER BY id LIMIT 1", host_id, as: Int64)
    Hotdish.db.writer.exec("DELETE FROM ips WHERE subnet_id = ?", subnet)
    free.times { |index| Hotdish.db.writer.exec("INSERT INTO ips (subnet_id, address, position, state) VALUES (?, ?, ?, 'free')", subnet, "10.0.0.#{index + 10}", index) }
  end

  def self.insert_vm(name : String, host_id : Int64 = 1_i64, desired : String = "running", status : String = "ready") : Int64
    count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms", as: Int64)
    image_id = Hotdish.db.reader.query_one("SELECT id FROM images LIMIT 1", as: Int64)
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb, desired_state, status) VALUES (?, ?, ?, ?, 2, 2048, 20, ?, ?)", host_id, name, "52:54:00:00:00:#{count.to_s(16).rjust(2, '0')}", image_id, desired, status).last_insert_id
  end

  def self.set_rule(key : String, threshold : Float64? = nil, duration : Int32? = nil, enabled : Bool = true) : Nil
    Hotdish.db.writer.exec("UPDATE alert_rules SET threshold = COALESCE(?, threshold), duration_seconds = COALESCE(?, duration_seconds), enabled = ? WHERE key = ?", threshold, duration, enabled ? 1 : 0, key)
  end

  def self.actor : Hotdish::Audit::Actor
    Hotdish::Audit::Actor.new("tester", "127.0.0.1")
  end

  def self.with_server(handler : Proc(HTTP::Server::Context, Nil), & : Int32 ->) : Nil
    server = HTTP::Server.new { |context| handler.call(context) }
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    Fiber.yield
    begin
      yield address.port
    ensure
      server.close
    end
  end
end
