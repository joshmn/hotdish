module Hotdish
  class LocalHost < Host
    class RescueMode
      def initialize(@host : LocalHost)
      end

      def rescue_enter(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : String
        check_rescue_name!(name)
        @host.disk_settler.settle_disks(name) unless RescueState.active?(name)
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
        raise Error.new("#{name} is still running. shut it down before booting the rescue system") if @host.inventory.domain_up?(name)
        base = spec.image.path
        unless File.exists?(base)
          raise Error.new("the rescue system boots from the #{spec.image.name} image, and that image isn't on #{@host.name} yet. Refresh images on #{@host.name}, then try again")
        end
        autostart = @host.domain(name).try(&.autostart) || false
        unless resumed
          FileUtils.rm_rf(dir)
          make_rescue_dirs(dir)
          File.write("#{saved}.new", original, perm: 0o600)
          File.write(File.join(dir, RescueState::STATE_FILE), "autostart=#{autostart ? "yes" : "no"}\n", perm: 0o600)
          File.rename("#{saved}.new", saved)
        end
        reporter.phase("preparing the rescue system")
        RescueDisk.new.prepare_rescue_disk(dir, base, reporter)
        reporter.phase("switching #{name} to the rescue system")
        nonce = RescueDisk.new.write_rescue_seed(name, spec, dir)
        rescue_xml = RescueXml.build(original, File.join(dir, RescueState::OVERLAY_FILE), File.join(dir, RescueState::SEED_FILE), File.join(dir, RescueState::NVRAM_FILE))
        Virsh.run!(["define", "/dev/stdin"], input: rescue_xml, timeout: Virsh::QUICK)
        Virsh.run(["autostart", "--disable", name], timeout: Virsh::QUICK)
        reporter.log("#{name} now boots the rescue system. Its own disk is untouched")
        RescueBoot.new(@host).start_rescue(name, spec, original, nonce, reporter)
        original
      rescue error : File::Error
        raise Error.new("couldn't prepare the rescue files for #{name}: #{error.message}")
      end

      def rescue_boot(name : String, spec : HostTypes::RescueSpec, reporter : Jobs::Reporter) : Nil
        check_rescue_name!(name)
        saved = RescueState.domain_file(name)
        raise Error.new("#{name} isn't in rescue mode on #{@host.name}") unless File.exists?(saved)
        original = File.read(saved)
        if @host.inventory.domain_up?(name)
          if RescueDisk.new.rescue_disk_attached?(name, original)
            reporter.log("the rescue system is already running with #{name}'s disk attached")
          else
            RescueDisk.new.attach_rescue_disk(name, original, reporter)
          end
          return
        end
        nonce = RescueDisk.new.write_rescue_seed(name, spec, RescueState.dir(name))
        RescueBoot.new(@host).start_rescue(name, spec, original, nonce, reporter)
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
        if @host.inventory.domain_up?(name) && (in_rescue || Dir.exists?(dir))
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
          @host.power(name, HostTypes::PowerAction::Start)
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

      private def shut_down_rescue(name : String, reporter : Jobs::Reporter) : Nil
        Virsh.ignoring_not_running(Virsh.run(["shutdown", name]))
        deadline = Time.instant + @host.rescue_shutdown_wait
        while Time.instant < deadline
          return unless @host.inventory.domain_up?(name)
          sleep @host.poll_interval
        end
        reporter.log("the rescue system didn't shut down within #{@host.rescue_shutdown_wait.total_seconds.to_i} seconds, so it's being turned off")
        Virsh.ignoring_not_running(Virsh.run(["destroy", name]))
      end

      private def restore_autostart(name : String, dir : String) : Nil
        state = File.join(dir, RescueState::STATE_FILE)
        wanted = File.exists?(state) ? File.read(state).includes?("autostart=yes") : true
        Virsh.run(wanted ? ["autostart", name] : ["autostart", "--disable", name], timeout: Virsh::QUICK)
      end
    end
  end
end
