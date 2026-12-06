require "./remote_helper"

alias LProtocol = Hotdish::Remote::Protocol

class LoopRig
  getter agent : SpecSupport::AgentRig
  getter registry = Hotdish::Remote::SessionRegistry.new
  getter liveness : Hotdish::Remote::Liveness
  property offset : Int64 = 0_i64
  getter host_id : Int64
  getter reconciled = [] of Int64
  getter rolled_up = [] of Int64
  getter session : Hotdish::Remote::Session? = nil

  def initialize(name : String = "rack", @version : String? = nil)
    @liveness = Hotdish::Remote::Liveness.new(-> { Hotdish::Remote.now + @offset })
    @host_id = SpecSupport.add_remote_host(name)
    @agent = SpecSupport::AgentRig.new(@host_id, name)
    Hotdish::Remote::Hooks.reconcile_host = ->(id : Int64) { @reconciled << id; nil }
    Hotdish::Remote::Hooks.rollup_hour = ->(hour : Int64) { @rolled_up << hour; nil }
    Hotdish::Hosts.clear
  end

  @agent_side : Hotdish::Remote::Transport? = nil

  def start : Nil
    controller, agent_side = Hotdish::Remote::MemoryTransport.pair
    @agent_side = agent_side
    remote = @registry.remote_for(@host_id, "rack")
    session = Hotdish::Remote::Session.new(@host_id, "rack", controller, remote, @liveness, @registry)
    @session = session
    spawn { session.run }
    spawn { @agent.client.serve(agent_side) }
  end

  def restart_panel : Nil
    @agent_side.try(&.close)
    @session.try(&.close)
    @registry.forget(@host_id)
    Hotdish::Hosts.clear
    Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline' WHERE id = ?", @host_id)
  end

  def remote : Hotdish::Remote::RemoteHost
    @registry.remote?(@host_id).not_nil!
  end

  def status : String
    Hotdish.db.reader.query_one("SELECT status FROM hosts WHERE id = ?", @host_id, as: String)
  end

  def settle : Nil
    SpecSupport.eventually { status == "online" }
  end
end

class MtlsRig
  getter listener : Hotdish::Remote::Listener
  getter host_id : Int64
  getter link : Hotdish::Remote::Agent::Link
  getter agent : SpecSupport::AgentRig? = nil
  getter panel_url : String

  def initialize
    SpecSupport.remote_paths
    SpecSupport.real_shell
    Hotdish::Remote::Controller.reset!
    Hotdish::Remote::PKI.ensure_server
    Hotdish::Remote::Controller.wire
    @listener = Hotdish::Remote::Listener.new("127.0.0.1", 0, Hotdish::Remote::TLS.server(Hotdish::Remote::PKI.server_cert_path, Hotdish::Remote::PKI.server_key_path, Hotdish::Remote::PKI.ca_path), Hotdish::Remote::Controller.registry, Hotdish::Remote::Controller.liveness).start
    @panel_url = "https://127.0.0.1:#{@listener.port}"
    token = Hotdish::Remote::Enrollment.create_token("rack", Hotdish::Audit::Actor.system)
    result = Hotdish::Remote::Agent.enroll(@panel_url, token)
    @host_id = result.host_id
    @link = Hotdish::Remote::Agent::Files.load_link.not_nil!
  end

  def start_agent : SpecSupport::AgentRig
    rig = SpecSupport::AgentRig.new(@host_id, "rack")
    connector = Hotdish::Remote::Agent::TLSConnector.new(@panel_url)
    client = Hotdish::Remote::Agent.build(rig.host, @link, rig.database, rig.box, connector, rig.notifier)
    spawn { client.serve(connector.control) }
    @agent = rig
    @client = client
    rig
  end

  def client : Hotdish::Remote::Agent::Client
    @client.not_nil!
  end

  @client : Hotdish::Remote::Agent::Client? = nil

  def finish : Nil
    @listener.close
    Hotdish::Remote::Controller.reset!
  end
end
