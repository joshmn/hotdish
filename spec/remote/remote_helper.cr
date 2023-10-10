require "../spec_helper"
require "../../src/hotdish/remote/remote"
require "../../src/hotdish/remote/protocol"
require "../../src/hotdish/remote/transport"
require "../../src/hotdish/remote/tls"
require "../../src/hotdish/remote/pki"
require "../../src/hotdish/remote/enrollment"
require "../../src/hotdish/remote/liveness"
require "../../src/hotdish/remote/stream_broker"
require "../../src/hotdish/remote/remote_host"
require "../../src/hotdish/remote/agent_config"
require "../../src/hotdish/remote/hooks"
require "../../src/hotdish/remote/event_applier"
require "../../src/hotdish/remote/session"
require "../../src/hotdish/remote/controller"
require "../../src/hotdish/remote/agent"
require "../../src/hotdish/remote/export"
require "./support/stubs"

module SpecSupport
  def self.remote_paths : String
    root = tmpdir
    Hotdish::Paths.root = root
    Hotdish::Paths.etc = File.join(root, "etc")
    root
  end

  def self.real_shell : Nil
    Hotdish::Shell.runner = Hotdish::Shell::ProcessRunner.new
  end

  def self.agent_database : Hotdish::Database
    database = Hotdish::Database.new(File.join(tmpdir, "agent.db"))
    database.migrate!(Hotdish::AGENT_MIGRATIONS)
    database
  end

  def self.add_remote_host(name : String = "rack", fingerprint : String? = nil, status : String = "offline") : Int64
    Hotdish.db.writer.exec("INSERT INTO hosts (name, kind, cert_fingerprint, status) VALUES (?, 'remote', ?, ?)", name, fingerprint, status).last_insert_id
  end
end

module SpecSupport
  def self.add_vm(host_id : Int64, name : String) : Int64
    image = Hotdish.db.reader.query_one?("SELECT id FROM images LIMIT 1", as: Int64) || Hotdish.db.writer.exec("INSERT INTO images (name, arch, family, version, osinfo, source_url, checksum_url, local_path, default_username, guest_agent_package) VALUES ('img', 'amd64', 'ubuntu', '22.04', 'ubuntu22.04', 'https://x/i', 'https://x/s', '/p', 'u', 'qemu-guest-agent')").last_insert_id
    mac = "52:54:00:%02x:%02x:%02x" % {Random.rand(256), Random.rand(256), Random.rand(256)}
    Hotdish.db.writer.exec("INSERT INTO vms (host_id, name, mac, image_id, vcpus, ram_mb, disk_gb) VALUES (?, ?, ?, ?, 1, 512, 5)", host_id, name, mac, image).last_insert_id
  end

  class MemoryConnector < Hotdish::Remote::Agent::Connector
    property transport : Hotdish::Remote::Transport? = nil

    def control : Hotdish::Remote::Transport
      transport || raise "no transport"
    end

    def stream(token : String) : HTTP::WebSocket
      raise "no streams in memory"
    end
  end

  def self.eventually(timeout : Time::Span = 3.seconds, &)
    deadline = Time.monotonic + timeout
    until yield
      raise "condition never became true" if Time.monotonic > deadline
      sleep 10.milliseconds
    end
  end

  class AgentRig
    getter host : TestHost
    getter database : Hotdish::Database
    getter client : Hotdish::Remote::Agent::Client
    getter connector = MemoryConnector.new
    getter notifier = RecordingNotifier.new
    getter pinger = RecordingPinger.new
    getter box : Hotdish::SecretBox

    def initialize(host_id : Int64 = 2_i64, name : String = "rack")
      @host = TestHost.new(host_id, name)
      @database = SpecSupport.agent_database
      @box = Hotdish::SecretBox.new(Random::Secure.random_bytes(32))
      link = Hotdish::Remote::Agent::Link.new("https://panel:8041", host_id, name)
      @client = Hotdish::Remote::Agent.build(@host, link, @database, @box, @connector, @notifier, @pinger)
    end

    def connect : Hotdish::Remote::Transport
      controller, agent = Hotdish::Remote::MemoryTransport.pair
      spawn { @client.serve(agent) }
      controller
    end
  end

  def self.read_frame(transport : Hotdish::Remote::Transport, timeout : Time::Span = 2.seconds) : Hotdish::Remote::Protocol::Frame
    Hotdish::Remote::Protocol.parse(transport.receive(timeout).not_nil!)
  end
end

Spec.before_each do
  Hotdish::Hosts.clear
  Hotdish::Monitoring::Alerts.reset!
  Hotdish::Remote::StreamBroker.reset!
end
