require "ecr"
require "socket"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "../runtime"
require "../rescue_state"
require "../jobs/reporter"
require "./virsh"
require "./parsers"
require "./cloud_init"
require "./rescue_xml"

module Hotdish
  class LocalHost < Host
    RESCUE_DISK_SIZE    = "10G"
    RESCUE_TARGET       = "vdb"
    RESCUE_MARKER       = "hotdish-rescue-ready-"
    RESCUE_SHUTDOWN     = 2.minutes
    RESCUE_CONSOLE_TAIL = 65536

    property rescue_wait_override : Time::Span? = nil
    property rescue_shutdown_wait : Time::Span = RESCUE_SHUTDOWN

    module RescueSeed
      PASSWORD_PATTERN = /\A[A-Za-z0-9-]{8,64}\z/

      class UserData
        include CloudInit::Quoting

        getter hostname : String
        getter username : String
        getter password : String
        getter ssh_keys : Array(String)
        getter motd : String
        getter marker : String

        def initialize(@hostname : String, @username : String, @password : String, @ssh_keys : Array(String), @motd : String, @marker : String)
        end

        ECR.def_to_s "#{__DIR__}/../../templates/ubuntu/rescue-user-data.ecr"
      end

      def self.hostname(name : String) : String
        "#{name[0, 56].rstrip('-')}-rescue"
      end

      def self.render(name : String, spec : HostTypes::RescueSpec, nonce : String) : CloudInit::Rendered
        raise Host::Error.new("#{name} isn't a valid VM name") unless CloudInit::NAME_PATTERN.matches?(name)
        raise Host::Error.new("#{spec.username} isn't a valid username") unless CloudInit::USERNAME_PATTERN.matches?(spec.username)
        raise Host::Error.new("the rescue password has to be 8 to 64 letters, numbers or dashes") unless PASSWORD_PATTERN.matches?(spec.password)
        raise Host::Error.new("the rescue marker isn't valid") unless nonce.matches?(/\A[a-f0-9]{6,32}\z/)
        host = hostname(name)
        keys = spec.ssh_keys.map(&.strip).reject(&.empty?).uniq
        user_data = UserData.new(host, spec.username, spec.password, keys, motd(name), "#{RESCUE_MARKER}#{nonce}").to_s
        meta_data = CloudInit::MetaData.new(host, "hotdish-rescue-#{name}-#{nonce}").to_s
        network = spec.network.try { |found| network_config(found) } || ""
        {user_data: user_data, meta_data: meta_data, network_config: network}
      end

      def self.motd(name : String) : String
        <<-TEXT
          Hot Dish rescue system for #{name}.

          #{name}'s own disk is /dev/vdb here. Check it with: lsblk -f /dev/vdb
          The Rescue mode section on #{name}'s page in Hot Dish has the
          mount steps for the system it runs.
          When you're done, run: sudo umount -R /mnt
          Then press Leave rescue in Hot Dish to boot #{name} from its own disk again.

          TEXT
      end

      private def self.network_config(network : HostTypes::NetworkSpec) : String
        raise Host::Error.new("#{network.mac} isn't a valid MAC address") unless network.mac.matches?(/\A(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\z/i)
        raise Host::Error.new("#{network.address} isn't a valid address") unless Socket::IPAddress.valid?(network.address)
        raise Host::Error.new("#{network.gateway} isn't a valid gateway address") unless Socket::IPAddress.valid?(network.gateway)
        network.dns.each { |server| raise Host::Error.new("#{server} isn't a valid dns server address") unless Socket::IPAddress.valid?(server) }
        limit = Socket::IPAddress.new(network.address, 0).family.inet6? ? 128 : 32
        raise Host::Error.new("#{network.prefix} isn't a valid prefix length for #{network.address}") unless (1..limit).includes?(network.prefix)
        CloudInit::NetworkConfig.new(network.mac.downcase, network.address, network.prefix, network.gateway, network.dns, network.on_link).to_s
      end
    end

    def rescue_enter(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : String
      check_rescue_name!(name)
      settle_disks(name) unless RescueState.active?(name)
      saved = RescueState.domain_file(name)
      dir = RescueState.dir(name)
      current = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      resumed = File.exists?(saved)
      original = if resumed
                   reporter.log("#{name} already has a rescue in progress, picking it up")
                   File.read(saved)
                 else
                   raise Error.new("#{name} already boots from a rescue disk, and Hot Dish has no saved copy of its normal settings to go back to") if RescueXml.rescue?(current)
                   current
                 end
      raise Error.new("#{name} is still running. shut it down before booting the rescue system") if domain_up?(name)
      base = spec.image.path
      unless File.exists?(base)
        raise Error.new("the rescue system boots from the #{spec.image.name} image, and that image isn't on #{@name} yet. Refresh images on #{@name}, then try again")
      end
      autostart = domain(name).try(&.autostart) || false
      unless resumed
        FileUtils.rm_rf(dir)
        make_rescue_dirs(dir)
        File.write("#{saved}.new", original, perm: 0o600)
        File.write(File.join(dir, RescueState::STATE_FILE), "autostart=#{autostart ? "yes" : "no"}\n", perm: 0o600)
        File.rename("#{saved}.new", saved)
      end
      reporter.phase("preparing the rescue system")
      prepare_rescue_disk(dir, base, reporter)
      reporter.phase("switching #{name} to the rescue system")
      nonce = write_rescue_seed(name, spec, dir)
      rescue_xml = RescueXml.build(original, File.join(dir, RescueState::OVERLAY_FILE), File.join(dir, RescueState::SEED_FILE), File.join(dir, RescueState::NVRAM_FILE))
      Virsh.run!(["define", "/dev/stdin"], input: rescue_xml, timeout: Virsh::QUICK)
      Virsh.run(["autostart", "--disable", name], timeout: Virsh::QUICK)
      reporter.log("#{name} now boots the rescue system. Its own disk is untouched")
      start_rescue(name, spec, original, nonce, reporter)
      original
    rescue error : File::Error
      raise Error.new("couldn't prepare the rescue files for #{name}: #{error.message}")
    end

    def rescue_boot(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : Nil
      check_rescue_name!(name)
      saved = RescueState.domain_file(name)
      raise Error.new("#{name} isn't in rescue mode on #{@name}") unless File.exists?(saved)
      original = File.read(saved)
      if domain_up?(name)
        if rescue_disk_attached?(name, original)
          reporter.log("the rescue system is already running with #{name}'s disk attached")
        else
          attach_rescue_disk(name, original, reporter)
        end
        return
      end
      nonce = write_rescue_seed(name, spec, RescueState.dir(name))
      start_rescue(name, spec, original, nonce, reporter)
    rescue error : File::Error
      raise Error.new("couldn't read the rescue files for #{name}: #{error.message}")
    end

    def rescue_leave(name : String, domain_xml : String?, start : Bool, reporter : Jobs::Reporter) : Nil
      check_rescue_name!(name)
      dir = RescueState.dir(name)
      saved = RescueState.domain_file(name)
      original = File.exists?(saved) ? File.read(saved) : domain_xml.presence
      current = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
      in_rescue = RescueXml.rescue?(current)
      if domain_up?(name) && (in_rescue || Dir.exists?(dir))
        reporter.phase("shutting down the rescue system")
        shut_down_rescue(name, reporter)
      end
      if in_rescue
        raise Error.new("Hot Dish has no saved copy of #{name}'s normal settings, so it can't put them back") unless original
        raise Error.new("the saved settings for #{name} point at the rescue disk, so they weren't used") if RescueXml.rescue?(original)
        source = RescueXml.primary_source(original, Paths.disk(name))
        raise Error.new("#{name}'s disk #{source} is missing, so its normal settings weren't put back") if source && !File.exists?(source)
        reporter.phase("putting #{name}'s normal settings back")
        Virsh.run!(["define", "/dev/stdin"], input: original, timeout: Virsh::QUICK)
      end
      restore_autostart(name, dir)
      FileUtils.rm_rf(dir)
      reporter.log("removed the rescue system. #{name} boots from its own disk again")
      if start
        reporter.phase("starting #{name}")
        power(name, HostTypes::PowerAction::Start)
      end
    rescue error : File::Error
      raise Error.new("couldn't clean up the rescue files for #{name}: #{error.message}")
    end

    private def check_rescue_name!(name : String) : Nil
      raise Error.new("#{name} isn't a valid VM name") unless Virsh::NAME_PATTERN.matches?(name)
    end

    private def make_rescue_dirs(dir : String) : Nil
      Dir.mkdir_p(Paths.rescues, 0o711)
      File.chmod(Paths.rescues, 0o711)
      Dir.mkdir_p(dir, 0o711)
      File.chmod(dir, 0o711)
    end

    private def prepare_rescue_disk(dir : String, base : String, reporter : Jobs::Reporter) : Nil
      copy = File.join(dir, RescueState::BASE_FILE)
      overlay = File.join(dir, RescueState::OVERLAY_FILE)
      File.delete?(overlay)
      unless File.exists?(copy)
        reporter.log("copying #{File.basename(base)} for the rescue system")
        partial = "#{copy}.partial"
        File.delete?(partial)
        Shell.run!("cp", ["--reflink=auto", base, partial], timeout: 30.minutes)
        File.rename(partial, copy)
      end
      format = Parsers::ImageInfo.format(Shell.run!("qemu-img", ["info", "--force-share", "--output=json", copy], timeout: Virsh::QUICK).stdout)
      Shell.run!("qemu-img", ["create", "-f", "qcow2", "-F", format, "-b", copy, overlay, RESCUE_DISK_SIZE], timeout: 2.minutes)
    end

    private def write_rescue_seed(name : String, spec : HostTypes::RescueSpec, dir : String) : String
      nonce = Random::Secure.hex(6)
      rendered = RescueSeed.render(name, spec, nonce)
      user_data = File.join(dir, "user-data")
      meta_data = File.join(dir, "meta-data")
      network_config = File.join(dir, "network-config")
      iso = File.join(dir, RescueState::SEED_FILE)
      begin
        File.write(user_data, rendered[:user_data], perm: 0o600)
        File.write(meta_data, rendered[:meta_data], perm: 0o600)
        args = [] of String
        unless rendered[:network_config].empty?
          File.write(network_config, rendered[:network_config], perm: 0o600)
          args << "--network-config=#{network_config}"
        end
        File.delete?(iso)
        Shell.run!("cloud-localds", args + [iso, user_data, meta_data], timeout: 2.minutes)
        File.chmod(iso, 0o600)
      ensure
        File.delete?(user_data)
        File.delete?(meta_data)
        File.delete?(network_config)
      end
      nonce
    end

    private def start_rescue(name : String, spec : HostTypes::RescueSpec, original : String, nonce : String, reporter : Jobs::Reporter) : Nil
      reporter.phase("starting the rescue system")
      Virsh.run!(["start", name])
      wait_for_rescue(name, spec, nonce, reporter)
      attach_rescue_disk(name, original, reporter)
    end

    private def wait_for_rescue(name : String, spec : HostTypes::RescueSpec, nonce : String, reporter : Jobs::Reporter) : Nil
      timeout = rescue_wait_override || self.class.agent_timeout(resolve_virt_type(spec.virt_type))
      marker = "#{RESCUE_MARKER}#{nonce}"
      started = Time.instant
      last_log = started
      restarts = 0
      reporter.phase("waiting for the rescue system to start")
      loop do
        reporter.check_cancelled!
        raise Error.new("Hot Dish is shutting down") if Runtime.stopping?
        if rescue_console(name).includes?(marker)
          reporter.log("the rescue system is up")
          return
        end
        unless domain_up?(name)
          raise Error.new("the rescue system powered off before it finished starting. The console log shows what it printed") if restarts >= Provisioner::MAX_DOMAIN_RESTARTS
          restarts += 1
          reporter.log("the rescue system restarted while starting up, which the firmware does once on a first boot. Starting it again (#{restarts} of #{Provisioner::MAX_DOMAIN_RESTARTS})")
          Virsh.run!(["start", name])
        end
        now = Time.instant
        if now - started >= timeout
          reporter.log("the rescue system didn't report ready within #{timeout.total_minutes.to_i} minutes, so #{name}'s disk is being attached anyway. Check the console")
          return
        end
        if now - last_log >= progress_interval
          last_log = now
          reporter.log("still waiting on the rescue system (#{(now - started).total_seconds.to_i}s of #{timeout.total_seconds.to_i}s)")
        end
        sleep poll_interval
      end
    end

    private def rescue_console(name : String) : String
      console_log(name, RESCUE_CONSOLE_TAIL)
    rescue Error
      ""
    end

    private def attach_rescue_disk(name : String, original : String, reporter : Jobs::Reporter) : Nil
      device = RescueXml.disk_device(original, RESCUE_TARGET, Paths.disk(name))
      Virsh.run!(["attach-device", name, "/dev/stdin", "--live"], input: device, timeout: Virsh::DEFAULT_TIMEOUT)
      reporter.log("attached #{name}'s own disk to the rescue system as /dev/#{RESCUE_TARGET}")
    end

    private def rescue_disk_attached?(name : String, original : String) : Bool
      source = RescueXml.primary_source(original, Paths.disk(name)) || return false
      rows = Parsers::Domblklist.parse(Virsh.run!(["domblklist", name, "--details"], timeout: Virsh::QUICK).stdout)
      rows.any? { |row| row.source == source }
    end

    private def shut_down_rescue(name : String, reporter : Jobs::Reporter) : Nil
      ignoring_not_running(Virsh.run(["shutdown", name]))
      deadline = Time.instant + rescue_shutdown_wait
      while Time.instant < deadline
        return unless domain_up?(name)
        sleep poll_interval
      end
      reporter.log("the rescue system didn't shut down within #{rescue_shutdown_wait.total_seconds.to_i} seconds, so it's being turned off")
      ignoring_not_running(Virsh.run(["destroy", name]))
    end

    private def restore_autostart(name : String, dir : String) : Nil
      state = File.join(dir, RescueState::STATE_FILE)
      wanted = File.exists?(state) ? File.read(state).includes?("autostart=yes") : true
      Virsh.run(wanted ? ["autostart", name] : ["autostart", "--disable", name], timeout: Virsh::QUICK)
    end
  end
end
