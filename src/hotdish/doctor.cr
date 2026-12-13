require "./core"

module Hotdish
  module Doctor
    Log = ::Log.for("doctor")

    enum Level
      Ok
      Fail
      Info
    end

    record Result, level : Level, name : String, detail : String? = nil do
      def line : String
        label = level.to_s.downcase
        text = detail ? "#{name}: #{detail}" : name
        "#{label.ljust(4)} #{text}"
      end

      def key : String
        name.downcase.gsub(/[^a-z0-9]+/, "-").strip('-')
      end
    end

    def self.run(config : Config = Config.load, io : IO = STDOUT) : Bool
      results = collect(config)
      results.each { |result| io.puts result.line }
      results.none?(&.level.fail?)
    end

    def self.alert_pass(config : Config = Config.load) : Nil
      host_id = Hosts.all.first?.try(&.id)
      failed = collect(config).select(&.level.fail?)
      failed.each do |result|
        Monitoring::Alerts.fire("host_drift", "doctor:#{result.key}", "doctor check failed: #{result.line.lstrip.lchop("fail").strip}", host_id)
      end
      failing = failed.map { |result| "doctor:#{result.key}" }.to_set
      Monitoring::Alerts.firing_for("host_drift").each do |alert|
        next if failing.includes?(alert.subject) || !alert.subject.starts_with?("doctor:")
        Monitoring::Alerts.resolve("host_drift", alert.subject)
      end
    rescue error
      Log.error(exception: error) { "doctor pass failed" }
    end

    def self.collect(config : Config) : Array(Result)
      results = [] of Result
      role = config.role
      controller = role.all? || role == Role::Controller
      host = role.all? || role == Role::Agent
      results.concat(controller_checks(config)) if controller
      results.concat(agent_database_checks) if role == Role::Agent
      results.concat(host_checks(config)) if host
      results << Result.new(Level::Info, "ipmi", "hotdish can't check ipmi. change its default password and keep it off the public internet")
      results
    end

    def self.controller_checks(config : Config) : Array(Result)
      results = [] of Result
      results.concat(database_checks)
      results.concat(key_checks)
      results << audit_check if Hotdish.db?
      results << disk_check("controller storage", Paths.controller)
      results << tools_check(%w[ssh ssh-keygen age age-keygen zstd])
      results
    end

    def self.database_checks : Array(Result)
      db = Hotdish.db?
      return [Result.new(Level::Fail, "db reachable", "no database at #{Paths.database}, start hotdish once or run the installer")] unless db
      reachable = begin
        db.reader.scalar("SELECT 1") == 1
      rescue error
        return [Result.new(Level::Fail, "db reachable", error.message)]
      end
      results = [Result.new(reachable ? Level::Ok : Level::Fail, "db reachable")]
      applied = db.reader.query_all("SELECT version FROM schema_migrations", as: Int32).to_set
      pending = CONTROLLER_MIGRATIONS.reject { |migration| applied.includes?(migration.version) }
      results << (pending.empty? ? Result.new(Level::Ok, "migrations applied") : Result.new(Level::Fail, "migrations applied", "#{pending.size} pending, restart hotdish to apply them: sudo systemctl restart hotdish"))
      results
    rescue error
      [Result.new(Level::Fail, "db reachable", error.message)]
    end

    def self.agent_database_checks : Array(Result)
      db = Hotdish.agent_db?
      return [Result.new(Level::Fail, "agent db reachable", "no database at #{Paths.agent_database}")] unless db
      db.reader.scalar("SELECT 1")
      applied = db.reader.query_all("SELECT version FROM schema_migrations", as: Int32).to_set
      pending = AGENT_MIGRATIONS.reject { |migration| applied.includes?(migration.version) }
      [
        Result.new(Level::Ok, "agent db reachable"),
        pending.empty? ? Result.new(Level::Ok, "agent migrations applied") : Result.new(Level::Fail, "agent migrations applied", "#{pending.size} pending, restart hotdish to apply them"),
      ]
    rescue error
      [Result.new(Level::Fail, "agent db reachable", error.message)]
    end

    def self.permission_check(name : String, path : String) : Result
      return Result.new(Level::Fail, name, "#{path} is missing, start hotdish once and it gets created") unless File.exists?(path)
      mode = File.info(path).permissions.value & 0o777
      return Result.new(Level::Ok, name, "#{path} is #{mode.to_s(8).rjust(4, '0')}") if (mode & 0o077) == 0
      Result.new(Level::Fail, name, "#{path} is #{mode.to_s(8).rjust(4, '0')} but should be 0600. fix it with: sudo chmod 600 #{path}")
    end

    def self.key_checks : Array(Result)
      [
        permission_check("secret key", Paths.secret_key),
        permission_check("ssh private key", Keys.ssh_private_key_path),
        permission_check("age identity", Keys.age_identity_path),
        File.exists?(Keys.ssh_public_key_path) ? Result.new(Level::Ok, "ssh public key") : Result.new(Level::Fail, "ssh public key", "#{Keys.ssh_public_key_path} is missing"),
      ]
    end

    def self.audit_check : Result
      broken = Audit.verify
      broken ? Result.new(Level::Fail, "audit chain", "broken at entry #{broken}, audit rows were changed or removed. copy the database somewhere safe and look into it before you carry on") : Result.new(Level::Ok, "audit chain", "intact")
    rescue error
      Result.new(Level::Fail, "audit chain", error.message)
    end

    def self.disk_check(name : String, path : String) : Result
      target = File.exists?(path) ? path : File.dirname(path)
      output = Shell.run("df", ["-Pk", target])
      return Result.new(Level::Fail, "#{name} disk", "couldn't read the disk space for #{target}") unless output.success?
      columns = output.stdout.lines.last?.try(&.split(/\s+/)) || [] of String
      free_kb = columns[3]?.try(&.to_i64?)
      total_kb = columns[1]?.try(&.to_i64?)
      return Result.new(Level::Fail, "#{name} disk", "couldn't make sense of the df output") unless free_kb && total_kb && total_kb > 0
      percent = free_kb * 100 // total_kb
      detail = "#{percent} percent free, #{Hotdish::Doctor.gigabytes(free_kb)} gb"
      percent >= 10 ? Result.new(Level::Ok, "#{name} disk", detail) : Result.new(Level::Fail, "#{name} disk", detail)
    end

    def self.zfs_check(path : String = Paths.host) : Result?
      output = Shell.run("zfs", ["list", "-H", "-t", "filesystem", "-o", "name,mountpoint,mounted,compression,recordsize"])
      return nil unless output.success?
      row = output.stdout.lines.map(&.split('\t')).find { |columns| columns[1]? == path }
      return nil unless row
      name, _, mounted, compression, recordsize = row[0], row[1], row[2]?, row[3]?, row[4]?
      return Result.new(Level::Fail, "zfs storage", "#{name} isn't mounted, so vm disks would land on the disk underneath #{path} instead. mount it with: sudo zfs mount #{name}") unless mounted == "yes"
      Result.new(Level::Ok, "zfs storage", "#{name}, compression #{compression || "unknown"}, record size #{recordsize || "unknown"}")
    end

    def self.gigabytes(kilobytes : Int64) : String
      (kilobytes / 1024.0 / 1024.0).round(1).to_s
    end

    def self.tools_check(tools : Array(String)) : Result
      missing = tools.reject { |tool| Process.find_executable(tool) }
      missing.empty? ? Result.new(Level::Ok, "required tools", tools.join(" ")) : Result.new(Level::Fail, "required tools", "missing #{missing.join(" ")}, install it with: sudo apt install #{missing.join(" ")}")
    end

    def self.host_checks(config : Config) : Array(Result)
      results = [] of Result
      results << disk_check("host storage", Paths.host)
      zfs_check.try { |result| results << result }
      if config.host_driver == "fake"
        results << Result.new(Level::Info, "host driver", "using the fake driver, so the libvirt and helper checks are skipped")
      else
        results.concat(libvirt_checks)
        results.concat(helper_checks)
        results.concat(group_checks)
        results.concat(kernel_checks)
      end
      results.concat(hardening_checks(config))
      results
    end

    def self.libvirt_checks : Array(Result)
      results = [] of Result
      uri = Shell.run("virsh", ["-c", "qemu:///system", "uri"])
      results << (uri.success? ? Result.new(Level::Ok, "libvirt connection") : Result.new(Level::Fail, "libvirt connection", "#{uri.stderr.strip.lines.first? || "virsh failed"}. if libvirt isn't running, try: sudo systemctl start libvirtd"))
      return results unless uri.success?
      if ENV["HOTDISH_SKIP_NWFILTER"]? == "1"
        results << Result.new(Level::Fail, "vm network filter", "HOTDISH_SKIP_NWFILTER is set, so vms can fake mac and ip addresses. unset it and restart hotdish")
      else
        filter = Shell.run("virsh", ["-c", "qemu:///system", "nwfilter-dumpxml", "clean-traffic"])
        results << (filter.success? ? Result.new(Level::Ok, "vm network filter", "clean-traffic is defined") : Result.new(Level::Fail, "vm network filter", "clean-traffic isn't available, #{filter.stderr.strip.lines.first? || "nwfilter-dumpxml failed"}"))
        results << (Process.find_executable("ebtables") || Process.find_executable("nft") ? Result.new(Level::Ok, "vm network filter backend", "ebtables or nft is installed") : Result.new(Level::Fail, "vm network filter backend", "neither ebtables nor nft is installed, so the vm filter can't work. install one with: sudo apt install ebtables"))
      end
      results
    end

    def self.helper_checks : Array(Result)
      path = Paths.helper
      return [Result.new(Level::Fail, "root helper", "#{path} isn't installed, run the installer again")] unless File.exists?(path)
      info = File.info(path)
      secure = info.owner_id == "0" && (info.permissions.value & 0o022) == 0 && File::Info.executable?(path)
      results = [secure ? Result.new(Level::Ok, "root helper", path) : Result.new(Level::Fail, "root helper", "#{path} must be owned by root, executable and not writable by others, run the installer again")]
      sudo = Shell.run("sudo", ["-n", "-l", path, "harden-check"])
      results << (sudo.success? ? Result.new(Level::Ok, "sudoers line", "hotdish is allowed to run the helper") : Result.new(Level::Fail, "sudoers line", "sudo won't let hotdish run the helper, run the installer again to put /etc/sudoers.d/hotdish back"))
      results
    end

    def self.kernel_checks : Array(Result)
      results = [] of Result
      unless Process.find_executable("virt-customize")
        results << Result.new(Level::Fail, "guest disk tools", "virt-customize is missing, so restoring a backup as a new vm won't work. install it with: sudo apt install libguestfs-tools")
        return results
      end
      unreadable = Dir.glob("/boot/vmlinuz-*").reject { |path| File::Info.readable?(path) }
      if unreadable.empty?
        results << Result.new(Level::Ok, "guest disk tools", "virt-customize can read the kernel")
      else
        results << Result.new(Level::Fail, "guest disk tools", "#{File.basename(unreadable.first)} isn't readable, so virt-customize can't start. run the installer again, or run: sudo dpkg-statoverride --update --add root root 0644 #{unreadable.first}")
      end
      results
    end

    def self.group_checks : Array(Result)
      groups = Shell.run("id", ["-nG", "hotdish"])
      return [] of Result unless groups.success?
      have = groups.stdout.split
      missing = %w[libvirt kvm systemd-journal].reject { |group| have.includes?(group) }
      [missing.empty? ? Result.new(Level::Ok, "hotdish groups", have.join(" ")) : Result.new(Level::Fail, "hotdish groups", "hotdish isn't in these groups: #{missing.join(" ")}. add it with: sudo usermod -aG #{missing.join(",")} hotdish, then restart hotdish")]
    end

    def self.hardening_checks(config : Config) : Array(Result)
      hosts = Hosts.all.select { |host| host.is_a?(LocalHost) || host.is_a?(FakeHost) }
      hosts = [LocalHost.new(1_i64, "local").as(Host)] if hosts.empty? && config.host_driver != "fake"
      hosts.flat_map do |host|
        host.hardening.map do |check|
          Result.new(check.fix == "info" ? Level::Info : (check.ok ? Level::Ok : Level::Fail), check.label.downcase, check.detail)
        end
      rescue error
        [Result.new(Level::Fail, "host hardening", "couldn't run the hardening checks: #{error.message}")]
      end
    end
  end
end
