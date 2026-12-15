require "../host"
require "file_utils"
require "./inventory"
require "./disk_inventory"
require "./vm_resources"
require "./image_store"
require "./networking"
require "./console"
require "./guest_commands"
require "./guest_timing"
require "./cloud_init"
require "./virt_install"
require "../runtime"

module Hotdish
  class LocalHost < Host
    class Provisioner
      KVM_AGENT_TIMEOUT   = 5.minutes
      TCG_AGENT_TIMEOUT   = 45.minutes
      MAX_DOMAIN_RESTARTS = 3
      TAILSCALE_KEY_PATH  = "/root/.hotdish-ts-key"

      def initialize(@name : String, @inventory : Inventory, @disks : DiskInventory, @resources : VMResources, @images : ImageStore, @networking : Networking, @console : Console, @agent : GuestAgent, @guest : GuestCommands, @timing : GuestTiming)
      end

      def self.agent_timeout(virt_type : String) : Time::Span
        virt_type == "kvm" ? KVM_AGENT_TIMEOUT : TCG_AGENT_TIMEOUT
      end

      def provision(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : String
        name = spec.name
        spec = @images.with_known_osinfo(spec, reporter)
        virt_type = @inventory.resolve_virt_type(spec.virt_type)
        VirtInstall.cpu_mode(virt_type, spec.cpu_mode)
        numa = numa_node(spec)
        rendered = CloudInit.render(spec)
        raise Error.new("#{@name} already has a VM named #{name}") if @inventory.domain(name)
        disk = Paths.disk(name)
        raise Error.new("#{disk} already exists, so #{name} can't be created on #{@name}") if File.exists?(disk)
        @resources.check_shaping!(spec.limits)
        @disks.check_kept_data_disks!(spec)
        seed_dir = File.join(Paths.seeds, name)
        Dir.mkdir_p(Paths.disks)
        Dir.mkdir_p(Paths.console_logs)
        make_seed_dirs(seed_dir)

        @images.ensure_image(spec.image, reporter)
        reporter.phase("preparing disk")
        Shell.run!("qemu-img", ["convert", "-O", "qcow2", spec.image.path, disk], timeout: 30.minutes)
        Shell.run!("qemu-img", ["resize", disk, "#{spec.disk_gb}G"], timeout: 5.minutes)
        reporter.check_cancelled!

        reporter.phase("writing the cloud-init settings")
        seed = write_seed(rendered, seed_dir)
        reporter.check_cancelled!

        reporter.phase("creating the VM on #{virt_type}")
        begin
          result = Shell.run!("virt-install", VirtInstall.args(spec, virt_type, disk, seed, Paths.console_log(name), numa), timeout: 10.minutes)
        rescue error : Exception
          FileUtils.rm_rf(seed_dir)
          begin
            File.delete?(disk) unless @inventory.domain(name)
          rescue Host::Error | Shell::Error | File::Error
          end
          raise error
        end
        result.stdout.lines.map(&.strip).reject(&.empty?).each { |line| reporter.log(line) }

        begin
          reporter.check_cancelled!
          @resources.apply_new_limits(spec, reporter)
          if rules = spec.firewall_rules
            reporter.phase("applying the firewall")
            begin
              @networking.set_firewall(name, spec.network.mac, spec.network.addresses, rules)
            rescue error : Host::Error
              reporter.log("couldn't apply the firewall, so #{name} has the basic traffic filter for now: #{error.message}")
              @networking.set_ip_filter(name, spec.network.mac, spec.network.addresses)
            end
          else
            reporter.phase("locking the VM to its address")
            @networking.set_ip_filter(name, spec.network.mac, spec.network.addresses)
          end
          reporter.check_cancelled!

          reporter.phase("waiting for guest agent")
          wait_for_agent(name, virt_type, reporter)
          wait_for_exec(name, reporter) if spec.image.unlock_guest_agent

          reporter.phase("waiting for cloud-init")
          wait_for_cloud_init(name, reporter)
          detach_seed(name, seed_dir, reporter)
          reporter.check_cancelled!

          run_post_boot(spec, reporter)
        rescue error : Exception
          Virsh.run(["autostart", "--disable", name])
          raise error
        end

        Virsh.run!(["autostart", name])
        Virsh.run!(["domuuid", name], timeout: Virsh::QUICK).stdout.strip
      end

      private def numa_node(spec : HostTypes::ProvisionSpec) : HostTypes::NumaNode?
        id = spec.numa.try(&.node) || return
        @resources.numa_nodes.find(&.id.==(id)) || raise Error.new("#{@name} has no NUMA node #{id}, so #{spec.name} can't be pinned to it")
      end

      private def make_seed_dirs(seed_dir : String) : Nil
        Dir.mkdir_p(Paths.seeds, 0o711)
        File.chmod(Paths.seeds, 0o711)
        Dir.mkdir_p(seed_dir, 0o711)
        File.chmod(seed_dir, 0o711)
      end

      private def write_seed(rendered : CloudInit::Rendered, seed_dir : String) : String
        user_data = File.join(seed_dir, "user-data")
        meta_data = File.join(seed_dir, "meta-data")
        network_config = File.join(seed_dir, "network-config")
        iso = File.join(seed_dir, "seed.iso")
        File.write(user_data, rendered[:user_data], perm: 0o600)
        File.write(meta_data, rendered[:meta_data], perm: 0o600)
        File.write(network_config, rendered[:network_config], perm: 0o600)
        Shell.run!("cloud-localds", ["--network-config=#{network_config}", iso, user_data, meta_data], timeout: 2.minutes)
        File.chmod(iso, 0o644)
        iso
      end

      private def wait_for_agent(name : String, virt_type : String, reporter : Jobs::Reporter) : Nil
        timeout = @timing.agent_wait_override || self.class.agent_timeout(virt_type)
        started = Time.instant
        last_log = started
        restarts = 0
        loop do
          reporter.check_cancelled!
          raise Error.new("shutting down") if Runtime.stopping?
          return if @agent.ping(name)
          now = Time.instant
          elapsed = now - started
          if elapsed >= timeout
            log_console_tail(name, reporter)
            raise AgentUnavailable.new("the guest agent on #{name} didn't answer within #{timeout.total_seconds.to_i} seconds")
          end
          if !@inventory.domain_up?(name) && restarts < MAX_DOMAIN_RESTARTS
            restarts += 1
            reporter.log("#{name} is off, starting it again (#{restarts} of #{MAX_DOMAIN_RESTARTS})")
            Virsh.run(["start", name])
          end
          if now - last_log >= @timing.progress_interval
            last_log = now
            reporter.log("still waiting for the guest agent, #{elapsed.total_seconds.to_i}s of #{timeout.total_seconds.to_i}s")
          end
          sleep @timing.poll_interval
        end
      end

      private def wait_for_exec(name : String, reporter : Jobs::Reporter) : Nil
        deadline = Time.instant + @timing.cloud_init_timeout
        last_error = ""
        loop do
          reporter.check_cancelled!
          raise Error.new("shutting down") if Runtime.stopping?
          begin
            return if @agent.exec(name, ["test", "-e", CloudInit::GUEST_AGENT_READY], timeout: 30.seconds).success?
          rescue error : Host::Error
            last_error = error.message.to_s
          end
          if Time.instant >= deadline
            raise Error.new("the guest agent on #{name} answers but won't run commands yet: #{last_error.presence || "no reason given"}")
          end
          sleep @timing.poll_interval
        end
      end

      private def log_console_tail(name : String, reporter : Jobs::Reporter) : Nil
        text = @console.console_log(name, 16384)
        lines = text.gsub(/\e\[[0-9;?]*[A-Za-z]/, "").lines.map(&.strip).reject(&.empty?).last(30)
        return if lines.empty?
        reporter.log("the last lines from #{name}'s console, which usually say what went wrong:")
        lines.each { |line| reporter.log("  #{line[0, 300]}") }
        if lines.any? { |line| line.includes?("Temporary failure resolving") || line.includes?("Ign:") || line.includes?("Could not connect") || line.includes?("Network is unreachable") }
          reporter.log("it looks like #{name} can't reach the internet. check the gateway on the host's Network tab, and ask your provider whether those IPs are live on this host's port and whether they allow extra MAC addresses")
        end
      rescue error
        reporter.log("couldn't read #{name}'s console: #{error.message}")
      end

      private def wait_for_cloud_init(name : String, reporter : Jobs::Reporter) : Nil
        result = @guest.run(name, ["cloud-init", "status", "--wait"], @timing.cloud_init_timeout, reporter)
        raise Error.new("cloud-init, the first-boot setup inside the VM, didn't finish in #{@timing.cloud_init_timeout.total_minutes.to_i} minutes") if timed_out?(result)
        log_output(reporter, result)
        case result.exit_code
        when 0 then reporter.log("cloud-init finished")
        when 2 then reporter.log("cloud-init finished with recoverable errors")
        else        raise Error.new("cloud-init failed with exit code #{result.exit_code}")
        end
      end

      private def detach_seed(name : String, seed_dir : String, reporter : Jobs::Reporter) : Nil
        disks = Virsh.run(["domblklist", name, "--details"], timeout: Virsh::QUICK)
        unless disks.success?
          reporter.log("couldn't read the disks of #{name}, leaving the seed disk attached: #{disks.stderr.strip}")
          return
        end
        target = Parsers::Domblklist.cdrom_target(Parsers::Domblklist.parse(disks.stdout))
        if target
          result = Virsh.run(["change-media", name, target, "--eject", "--config", "--live", "--force"])
          unless result.success?
            reporter.log("couldn't eject the seed disk, leaving it attached: #{result.stderr.strip}")
            return
          end
        end
        FileUtils.rm_rf(seed_dir)
        reporter.log("seed disk detached")
      end

      private def run_post_boot(spec : HostTypes::ProvisionSpec, reporter : Jobs::Reporter) : Nil
        name = spec.name
        files = [] of String
        begin
          spec.startup_scripts.each_with_index do |script, index|
            reporter.check_cancelled!
            path = "/root/hotdish-startup-#{index + 1}.sh"
            reporter.phase("running startup script #{index + 1} (#{script.name})")
            Log.debug { "startup script #{index + 1} for #{name}: #{script.body}" }
            @agent.write_file(name, path, script.body, 0o700)
            files << path
            run_step(name, ["/bin/bash", path], reporter, "startup script #{script.name}", @timing.script_timeout)
          end
          key = spec.tailscale_auth_key.presence
          if key
            reporter.check_cancelled!
            reporter.phase("installing tailscale")
            files << "/root/ts.sh"
            run_step(name, ["curl", "-fsSL", "https://tailscale.com/install.sh", "-o", "/root/ts.sh"], reporter, "tailscale download", 5.minutes)
            run_step(name, ["sh", "/root/ts.sh"], reporter, "tailscale install", 15.minutes)
            reporter.phase("joining your tailnet")
            files << TAILSCALE_KEY_PATH
            @agent.write_file(name, TAILSCALE_KEY_PATH, key, 0o600)
            run_step(name, ["tailscale", "up", "--auth-key=file:#{TAILSCALE_KEY_PATH}", "--hostname=#{name}"], reporter, "tailscale up", 5.minutes, [key])
          else
            reporter.log("no Tailscale key set, skipping Tailscale")
          end
        ensure
          remove_guest_files(name, files, reporter)
        end
      end

      private def run_step(name : String, argv : Array(String), reporter : Jobs::Reporter, label : String, timeout : Time::Span, redact : Array(String) = [] of String) : Nil
        result = @guest.run(name, argv, timeout, reporter, redact)
        log_output(reporter, result)
        raise Error.new("#{label} timed out after #{timeout.total_minutes.to_i} minutes") if timed_out?(result)
        raise Error.new("#{label} failed with exit code #{result.exit_code}") unless result.success?
      end

      private def timed_out?(result : HostTypes::ExecResult) : Bool
        result.timed_out || result.exit_code == 124 || result.exit_code == 137
      end

      private def remove_guest_files(name : String, files : Array(String), reporter : Jobs::Reporter) : Nil
        return if files.empty?
        @agent.exec(name, ["rm", "-f"] + files, timeout: 30.seconds)
      rescue error : Error
        reporter.log("couldn't remove #{files.join(" ")} from #{name}: #{error.message}")
      end

      private def log_output(reporter : Jobs::Reporter, result : HostTypes::ExecResult) : Nil
        {result.stdout, result.stderr}.each do |stream|
          stream.each_line { |line| reporter.log(line.rstrip) unless line.strip.empty? }
        end
      end
    end
  end
end
