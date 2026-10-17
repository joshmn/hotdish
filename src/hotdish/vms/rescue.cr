require "json"
require "./service"
require "./rescue_steps"

module Hotdish
  module VMs
    module Rescue
      DISK_DEVICE      = "/dev/vdb"
      PARTITION        = "/dev/vdb1"
      ARCHES           = Set{"amd64", "arm64"}
      PASSWORD_LETTERS = "abcdefghjkmnpqrstuvwxyz23456789"
      INTERRUPTED      = "interrupted by a panel restart"

      record Session,
        vm_id : Int64,
        phase : String,
        was_running : Bool,
        error : String?,
        started_by : String,
        started_at : Int64,
        updated_at : Int64 do
        include JSON::Serializable

        def ready? : Bool
          phase == "ready"
        end

        def stuck? : Bool
          phase == "stuck"
        end

        def working? : Bool
          phase.in?("entering", "booting", "leaving")
        end
      end

      def self.find?(vm_id : Int64) : Session?
        Hotdish.db.reader.query_one?(
          "SELECT vm_id, phase, was_running, error, started_by, started_at, updated_at FROM vm_rescues WHERE vm_id = ?", vm_id
        ) do |rs|
          Session.new(rs.read(Int64), rs.read(String), rs.read(Int64) == 1, rs.read(String?), rs.read(String), rs.read(Int64), rs.read(Int64))
        end
      end

      def self.password(vm_id : Int64) : String?
        stored = Hotdish.db.reader.query_one?("SELECT password FROM vm_rescues WHERE vm_id = ?", vm_id, as: String)
        stored.try { |value| Hotdish.secret_box.decrypt(value) }
      end

      def self.new_password : String
        Array.new(4) { Array.new(4) { PASSWORD_LETTERS[Random::Secure.rand(PASSWORD_LETTERS.size)] }.join }.join("-")
      end

      def self.enter(vm : VM, stop : Bool, actor : Audit::Actor) : Int64
        details = {"stop" => stop.to_s}
        Service.guarded(vm, actor, "vm.rescue", details) do |current|
          raise Error.new("#{current.name} is moving to another host. Try rescue once the move finishes") if Moving.active?(current.id)
          RescueSteps.refusal(current).try { |reason| raise ValidationError.new(reason) }
          host = Service.host_for(current)
          image = rescue_image(current, host)
          info = host.domain(current.name) || raise Error.new("#{current.name} isn't defined on #{host.name}, so there's nothing to rescue")
          running = !info.state.shut_off? && !info.state.crashed?
          if running && !stop
            raise ValidationError.new("#{current.name} is running. Hot Dish has to shut it down before it boots the rescue system, so confirm the shutdown first")
          end
          if running && current.protected?
            raise ProtectedError.new("#{current.name} is protected, so Hot Dish won't shut it down for rescue. Turn protection off first, or shut it down from inside the VM")
          end
          raise Error.new("a backup of #{current.name} is running. Wait for it to finish, then try rescue again") if backup_running?(current.id)
          password = new_password
          spec = build_spec(current, host, image, password)
          Hotdish.db.transaction do |conn|
            conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", current.id)
            conn.exec(
              "INSERT INTO vm_rescues (vm_id, phase, password, was_running, started_by) VALUES (?, 'entering', ?, ?, ?)",
              current.id, Hotdish.secret_box.encrypt(password), running ? 1 : 0, actor.name
            )
            conn.exec("UPDATE vms SET updated_at = unixepoch() WHERE id = ?", current.id)
          end
          Repo.publish_state(current.id)
          details["image"] = image.name
          details["was_running"] = running.to_s
          begin
            job_id = Service.enqueue_claimed("vm.rescue", host, current.id, current.name, actor, {"was_running" => running.to_s, "image" => image.name}) do |reporter|
              run_enter(host, current, spec, running, actor, reporter)
            end
          rescue error
            forget(current.id)
            raise error
          end
          details["job_id"] = job_id.to_s
          job_id
        end
      end

      def self.boot(vm : VM, actor : Audit::Actor) : Int64
        details = {} of String => String
        Service.guarded(vm, actor, "vm.rescue_boot", details, ready: false) do |current|
          session = in_rescue!(current)
          host = Service.host_for(current)
          password = password(current.id) || raise Error.new("the rescue password for #{current.name} is missing. Leave rescue, then start it again")
          spec = build_spec(current, host, rescue_image(current, host), password)
          set_phase(current.id, "booting")
          begin
            job_id = Service.enqueue_claimed("vm.rescue_boot", host, current.id, current.name, actor, {} of String => String) do |reporter|
              run_boot(host, current, spec, actor, reporter)
            end
          rescue error
            set_phase(current.id, session.phase)
            raise error
          end
          details["job_id"] = job_id.to_s
          job_id
        end
      end

      def self.leave(vm : VM, actor : Audit::Actor) : Int64
        details = {} of String => String
        Service.guarded(vm, actor, "vm.rescue_leave", details, ready: false) do |current|
          session = in_rescue!(current)
          host = Service.host_for(current)
          saved = Hotdish.db.reader.query_one?("SELECT domain_xml FROM vm_rescues WHERE vm_id = ?", current.id, as: String?)
          set_phase(current.id, "leaving")
          begin
            job_id = Service.enqueue_claimed("vm.rescue_leave", host, current.id, current.name, actor, {} of String => String) do |reporter|
              run_leave(host, current, saved, actor, reporter)
            end
          rescue error
            set_phase(current.id, session.phase)
            raise error
          end
          details["job_id"] = job_id.to_s
          job_id
        end
      end

      def self.interrupted(vm : VM, reporter : Jobs::Reporter) : Nil
        return unless find?(vm.id)
        Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = 'stuck', error = ?, updated_at = unixepoch() WHERE vm_id = ?", INTERRUPTED, vm.id)
        Repo.publish_state(vm.id)
        reporter.log("#{vm.name} stays in rescue mode. Use Leave rescue to put it back, or Boot the rescue system again")
      end

      def self.rescue_image(vm : VM, host : Host) : Image
        arch = Images.arch_for(host)
        unless ARCHES.includes?(arch)
          raise Error.new("rescue mode only works on amd64 and arm64 hosts, and #{host.name} is #{arch}")
        end
        own = Images.find?(vm.image_id)
        return own if own && own.arch == arch && own.family == "ubuntu" && !own.custom?
        Images.default_for(arch).try { |image| return image if image.family == "ubuntu" && !image.custom? }
        Images.for_os_any?(OsProfiles::DEFAULT_ID, arch).try { |image| return image } if Images.default_for(arch).try(&.custom?)
        raise Error.new("there's no Ubuntu #{arch} image to boot the rescue system from. Add one, or turn one on, under Images first")
      end

      def self.build_spec(vm : VM, host : Host, image : Image, password : String) : HostTypes::RescueSpec
        keys = SSHKeys.all.map(&.public_key)
        begin
          keys << Keys.ssh_public_key
        rescue
        end
        network = IpPool.address_for(vm.id).try do |address|
          HostTypes::NetworkSpec.new("", vm.mac, address.address, address.prefix, address.gateway, address.dns, address.on_link)
        end
        HostTypes::RescueSpec.new(RescueSteps.login(vm), password, keys, Images.to_spec(image), network, Settings.string("host.virt_type"))
      end

      private def self.in_rescue!(vm : VM) : Session
        raise Error.new("#{vm.name} isn't in rescue mode") unless vm.status == "rescue"
        find?(vm.id) || raise Error.new("#{vm.name} is marked as in rescue mode, but Hot Dish has no record of it. Use Leave rescue to put it back")
      end

      private def self.backup_running?(vm_id : Int64) : Bool
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM backups WHERE vm_id = ? AND status = 'running'", vm_id, as: Int64) > 0
      end

      private def self.set_phase(vm_id : Int64, phase : String, error : String? = nil) : Nil
        Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = ?, error = ?, updated_at = unixepoch() WHERE vm_id = ?", phase, error, vm_id)
        Repo.publish_state(vm_id)
      end

      private def self.forget(vm_id : Int64) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", vm_id)
          conn.exec("UPDATE vms SET updated_at = unixepoch() WHERE id = ?", vm_id)
        end
        Repo.publish_state(vm_id)
      end

      private def self.run_enter(host : Host, vm : VM, spec : HostTypes::RescueSpec, was_running : Bool, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        begin
          stop_for_rescue(host, vm, reporter) if was_running
          xml = host.rescue_enter(vm.name, spec, reporter)
          Hotdish.db.writer.exec("UPDATE vm_rescues SET phase = 'ready', domain_xml = ?, error = NULL, updated_at = unixepoch() WHERE vm_id = ?", xml, vm.id)
          Repo.publish_state(vm.id)
          reporter.log("#{vm.name} is in rescue mode. Its own disk is #{DISK_DEVICE} inside the rescue system")
          Audit.record("vm.rescued", actor, vm.name, {"image" => spec.image.name})
        rescue error
          message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
          reporter.log("the rescue system didn't start: #{message}")
          Audit.record("vm.rescued", actor, vm.name, {"error" => message}, Audit::Result::Failed)
          roll_back(host, vm, was_running, message, reporter)
          raise error
        end
      end

      private def self.roll_back(host : Host, vm : VM, was_running : Bool, message : String, reporter : Jobs::Reporter) : Nil
        reporter.phase("putting #{vm.name} back the way it was")
        host.rescue_leave(vm.name, nil, was_running, reporter)
        forget(vm.id)
        reporter.log(was_running ? "#{vm.name} is back on its own disk and starting" : "#{vm.name} is back on its own disk and stays off")
      rescue error
        reporter.log("couldn't put #{vm.name} back: #{error.message}. Use Leave rescue to try again")
        set_phase(vm.id, "stuck", "the rescue system didn't start: #{message}. Putting #{vm.name} back also failed: #{error.message}")
      end

      private def self.run_boot(host : Host, vm : VM, spec : HostTypes::RescueSpec, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        host.rescue_boot(vm.name, spec, reporter)
        set_phase(vm.id, "ready")
        Audit.record("vm.rescue_booted", actor, vm.name)
      rescue error
        message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
        set_phase(vm.id, "stuck", "the rescue system didn't start again: #{message}")
        Audit.record("vm.rescue_booted", actor, vm.name, {"error" => message}, Audit::Result::Failed)
        raise error
      end

      private def self.run_leave(host : Host, vm : VM, saved : String?, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        host.rescue_leave(vm.name, saved, true, reporter)
        Hotdish.db.transaction do |conn|
          conn.exec("DELETE FROM vm_rescues WHERE vm_id = ?", vm.id)
          conn.exec("UPDATE vms SET desired_state = 'running', updated_at = unixepoch() WHERE id = ?", vm.id)
        end
        Repo.publish_state(vm.id)
        reporter.log("#{vm.name} left rescue mode and is starting from its own disk")
        Audit.record("vm.rescue_left", actor, vm.name)
      rescue error
        message = error.is_a?(Jobs::Cancelled) ? "cancelled" : error.message.to_s
        set_phase(vm.id, "stuck", "leaving rescue didn't finish: #{message}")
        Audit.record("vm.rescue_left", actor, vm.name, {"error" => message}, Audit::Result::Failed)
        raise error
      end

      private def self.stop_for_rescue(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        reporter.phase("shutting down #{vm.name}")
        host.power(vm.name, HostTypes::PowerAction::Shutdown)
        return if wait_for_off(host, vm.name, Service.shutdown_timeout)
        reporter.log("#{vm.name} didn't shut down within #{Service.shutdown_timeout.total_seconds.to_i} seconds, so Hot Dish is turning it off")
        host.power(vm.name, HostTypes::PowerAction::ForceOff)
        raise Error.new("#{vm.name} didn't turn off, so Hot Dish didn't start the rescue system") unless wait_for_off(host, vm.name, Service.force_off_timeout)
      end

      private def self.wait_for_off(host : Host, name : String, timeout : Time::Span) : Bool
        deadline = Time.instant + timeout
        loop do
          info = host.domain(name)
          return true if info.nil? || info.state.shut_off? || info.state.crashed?
          return false if Time.instant >= deadline
          sleep Service.poll_interval
        end
      end
    end
  end
end
