require "file_utils"
require "json"

module Hotdish
  module Tailscale
    module PanelNode
      Log = ::Log.for("panel-address")

      ADDRESS_KEY   = "tailscale.panel_address"
      NAME_KEY      = "tailscale.panel_name"
      HOST_KEY      = "tailscale.panel_node_host"
      IPS_KEY       = "tailscale.panel_node_ips"
      SWITCH        = "HOTDISH_TAILNET_ADDRESS"
      HTTPS_PAGE    = "https://console.tailscale.com/admin/dns"
      SOCKET_LIMIT  = 100
      BUSY_PAUSE    = 10.seconds
      READY_PAUSE   = 30.seconds
      LONGEST_PAUSE = 15.minutes
      LOOPBACKS     = {"127.0.0.1", "localhost", "0.0.0.0", "::", "[::]"}

      enum Phase
        Off
        Working
        Ready
        Blocked
      end

      record State, phase : Phase, message : String, url : String? = nil, link : String? = nil

      record Status, backend : String, host : String, dns_name : String, addresses : Array(String), https : Bool

      class Blocked < Exception
        getter link : String?

        def initialize(message : String, @link : String? = nil)
          super(message)
        end
      end

      class_property launcher : Proc(Process?) = -> { launch.as(Process?) }
      class_property finder : Proc(String, Bool) = ->(name : String) { !Process.find_executable(name).nil? }
      class_getter state : State = State.new(Phase::Off, "")

      @@listen = "127.0.0.1"
      @@port = 8040
      @@process : Process? = nil
      @@served : String? = nil
      @@failures = 0
      @@wake = Channel(Nil).new(1)

      def self.start(listen : String, port : Int32) : Nil
        configure(listen, port)
        spawn(name: "panel-address") do
          until Runtime.stopping?
            tick
            select
            when @@wake.receive
              @@failures = 0
            when timeout(pause)
            end
          end
        end
      end

      def self.configure(listen : String, port : Int32) : Nil
        @@listen = listen
        @@port = port
        @@served = nil
        @@failures = 0
        @@state = State.new(Phase::Off, "")
      end

      def self.wake : Nil
        @@state = State.new(Phase::Working, "Getting the panel's address ready. This takes up to a minute.") if wanted? && !state.phase.ready? && Tailscale.client?
        select
        when @@wake.send(nil)
        else
        end
      end

      def self.stop : Nil
        process = @@process
        @@process = nil
        process.try(&.terminate)
      rescue error : RuntimeError
        Log.debug { "tailscaled was already gone: #{error.message}" }
      end

      def self.wanted? : Bool
        Settings.bool(ADDRESS_KEY) && !switched_off? && !moved?
      end

      def self.switched_off? : Bool
        ENV[SWITCH]? == "off"
      end

      def self.host? : String?
        Settings.string(HOST_KEY).presence
      end

      def self.directory : String
        File.join(Paths.controller, "tailnet")
      end

      def self.socket : String
        path = File.join(directory, "tailscaled.sock")
        path.bytesize > SOCKET_LIMIT ? File.join(Dir.tempdir, "hotdish-tailnet.sock") : path
      end

      def self.tick : Nil
        previous = state
        @@state = refresh
        @@failures = 0 if state.phase.ready?
        announce(previous)
      rescue error : Blocked
        @@failures = 0
        @@state = State.new(Phase::Blocked, error.message.to_s, link: error.link)
        announce(previous) if previous
      rescue error : Tailscale::Error | Shell::Error | File::Error | IO::Error
        failed(State.new(Phase::Blocked, "Couldn't set up the panel's address: #{error.message}"))
      rescue error
        Log.error(exception: error) { "the panel address check broke" }
        failed(State.new(Phase::Blocked, "Couldn't set up the panel's address. The panel's log has the details."))
      end

      def self.pause : Time::Span
        return READY_PAUSE if state.phase.ready? || (state.phase.blocked? && @@failures == 0)
        return BUSY_PAUSE if @@failures <= 1
        {BUSY_PAUSE * (2 ** {@@failures - 1, 10}.min), LONGEST_PAUSE}.min
      end

      private def self.refresh : State
        unless wanted?
          moved? ? stop : retire
          return State.new(Phase::Off, "")
        end
        return State.new(Phase::Off, "Add an OAuth client and the panel gets its own address on your tailnet.") unless joined? || Tailscale.client?
        raise Blocked.new("Tailscale isn't installed on the panel's machine, so the panel can't have its own address.") unless finder.call("tailscaled") && finder.call("tailscale")
        destination = target
        status = read_status || return boot
        case status.backend
        when "Running"
          publish(status, destination)
        when "NeedsLogin", "Stopped"
          join
          working
        else
          working
        end
      end

      private def self.working : State
        State.new(Phase::Working, "Joining your tailnet. This takes up to a minute.")
      end

      private def self.boot : State
        unless running?
          Dir.mkdir_p(directory, 0o700)
          File.chmod(directory, 0o700)
          @@served = nil
          @@process = launcher.call
        end
        working
      end

      private def self.target : String
        raise Blocked.new("The panel only listens on #{@@listen}. Set it to listen on 127.0.0.1 and it can have its own address.") unless LOOPBACKS.includes?(@@listen)
        "http://127.0.0.1:#{@@port}"
      end

      private def self.publish(status : Status, destination : String) : State
        wanted = Settings.string(NAME_KEY)
        if status.host != wanted
          cli!(["set", "--hostname=#{wanted}"])
          return working
        end
        return working if status.dns_name.empty?
        remember(status)
        unless status.https
          raise Blocked.new("Your tailnet doesn't have HTTPS turned on yet. Press Enable HTTPS on Tailscale's DNS page and Hot Dish does the rest.", HTTPS_PAGE)
        end
        signature = "#{status.dns_name} #{destination}"
        unless @@served == signature
          cli!(["serve", "reset"])
          cli!(["serve", "--bg", "--https=443", destination])
          @@served = signature
        end
        State.new(Phase::Ready, "The panel is on your tailnet.", "https://#{status.dns_name}")
      end

      private def self.join : Nil
        client = Tailscale.client? || raise Blocked.new("The panel needs to join your tailnet again. Add an OAuth client so it can.")
        forget_previous(client)
        key = client.mint_auth_key(Settings.list("tailscale.tags"), "hotdish panel")
        path = File.join(directory, "join.key")
        begin
          File.delete?(path)
          File.write(path, key, perm: 0o600)
          cli!(["up", "--reset", "--auth-key=file:#{path}", "--hostname=#{Settings.string(NAME_KEY)}", "--accept-dns=false", "--timeout=60s"], 75.seconds, [key])
        ensure
          File.delete?(path)
        end
        @@served = nil
      end

      private def self.forget_previous(client : Client) : Nil
        device = recorded_device(client) || return
        if device.online
          raise Blocked.new("Another copy of this panel is still using #{host? || device.hostname}. Turn it off and this one takes over.")
        end
        client.delete_device(device.id)
      end

      private def self.recorded_device(client : Client) : Device?
        addresses = Settings.list(IPS_KEY)
        return if addresses.empty?
        tags = Settings.list("tailscale.tags")
        client.devices.find { |device| device.addresses.any? { |address| addresses.includes?(address) } && device.tags.any? { |tag| tags.includes?(tag) } }
      end

      private def self.retire : Nil
        return unless joined?
        leave_tailnet
        stop
        FileUtils.rm_rf(directory)
        Settings.delete(HOST_KEY)
        Settings.delete(IPS_KEY)
        @@served = nil
        Log.info { "took the panel's address off the tailnet" }
      end

      private def self.leave_tailnet : Nil
        cli(["logout"], 15.seconds) if finder.call("tailscale")
        client = Tailscale.client? || return
        recorded_device(client).try { |device| client.delete_device(device.id) }
      rescue error : Tailscale::Error
        Log.warn { "couldn't delete the panel's tailscale device, remove it on the machines page: #{error.message}" }
      end

      private def self.remember(status : Status) : Nil
        addresses = status.addresses.join(", ")
        Settings.set(HOST_KEY, status.dns_name) unless host? == status.dns_name
        Settings.set(IPS_KEY, addresses) unless Settings.string(IPS_KEY) == addresses
      end

      private def self.read_status : Status?
        return unless Dir.exists?(directory)
        result = cli(["status", "--json"], 10.seconds)
        return unless result.success?
        parsed = JSON.parse(result.stdout)
        node = parsed["Self"]?
        Status.new(
          backend: parsed["BackendState"]?.try(&.as_s?) || "",
          host: node.try(&.["HostName"]?).try(&.as_s?) || "",
          dns_name: (node.try(&.["DNSName"]?).try(&.as_s?) || "").rstrip('.').downcase,
          addresses: parsed["TailscaleIPs"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String,
          https: !(parsed["CertDomains"]?.try(&.as_a?) || [] of JSON::Any).empty?
        )
      rescue JSON::ParseException
        nil
      end

      private def self.cli(args : Array(String), limit : Time::Span = 30.seconds) : Shell::Result
        Shell.run("tailscale", ["--socket=#{socket}"] + args, timeout: limit)
      end

      private def self.cli!(args : Array(String), limit : Time::Span = 30.seconds, redact : Array(String) = [] of String) : Shell::Result
        Shell.run!("tailscale", ["--socket=#{socket}"] + args, timeout: limit, redact: redact)
      end

      private def self.joined? : Bool
        Dir.exists?(directory)
      end

      private def self.moved? : Bool
        !Settings.string("panel.moved_to").empty?
      end

      private def self.running? : Bool
        process = @@process
        !process.nil? && process.exists?
      end

      private def self.launch : Process?
        args = ["--tun=userspace-networking", "--statedir=#{directory}", "--socket=#{socket}", "--port=0"]
        env = {"HOME" => directory, "TS_LOGS_DIR" => directory}
        process = Process.new("tailscaled", args, env: env, input: Process::Redirect::Close, output: Process::Redirect::Close, error: Process::Redirect::Close)
        spawn(name: "panel-address-wait") do
          process.wait
          Log.warn { "the panel's tailscaled exited, starting it again soon" } if @@process == process && !Runtime.stopping?
        end
        process
      end

      private def self.failed(result : State) : Nil
        previous = state
        @@failures += 1
        @@state = result
        announce(previous)
      end

      private def self.announce(previous : State) : Nil
        return if previous == state
        case state.phase
        when .ready?
          Log.info { "the panel is at #{state.url}" }
        when .blocked?
          Log.warn { state.message }
        end
      end
    end
  end
end
