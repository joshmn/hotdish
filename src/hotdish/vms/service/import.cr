require "json"
require "../service"
require "../restarts"
require "./guest"
require "../import"
require "../guest_os"
require "../../backups/domain_xml"
require "../../paths"

module Hotdish
  module VMs
    module Service
      record ImportPick, name : String, username : String

      GIB = 1024_i64 * 1024 * 1024

      ADD_KEY = <<-'SH'
        set -e
        home=$(getent passwd "$1" | cut -d: -f6)
        [ -n "$home" ] || exit 3
        key=$(cat)
        install -d -m 700 -o "$1" -g "$(id -gn "$1")" "$home/.ssh"
        touch "$home/.ssh/authorized_keys"
        grep -qxF "$key" "$home/.ssh/authorized_keys" || printf '%s\n' "$key" >> "$home/.ssh/authorized_keys"
        chown "$1:$(id -gn "$1")" "$home/.ssh/authorized_keys"
        chmod 600 "$home/.ssh/authorized_keys"
        SH

      BACKUP_NETWORK = <<-'SH'
        set -e
        rm -rf "$1.hotdish-backup"
        cp -a "$1" "$1.hotdish-backup"
        find "$1" -maxdepth 1 -type f ! -name "$2" -delete
        SH

      RESTORE_NETWORK = <<-'SH'
        set -e
        rm -rf "$1"
        cp -a "$1.hotdish-backup" "$1"
        SH

      CLOUD_INIT_NETWORK_OFF = <<-'SH'
        if [ -d /etc/cloud/cloud.cfg.d ]; then printf 'network: {config: disabled}\n' > /etc/cloud/cloud.cfg.d/99-hotdish-network.cfg; fi
        SH

      class_property import_agent_wait : Time::Span = 3.minutes

      def self.bring_in(host_id : Int64, picks : Array(ImportPick), actor : Audit::Actor, restart_at : Time? = nil, now : Time = Time.utc) : Int64
        raise ValidationError.new("pick at least one VM to bring in") if picks.empty?
        if at = restart_at
          raise ValidationError.new("pick a restart time in the future") if at <= now
          raise ValidationError.new("pick a restart time within the next #{Restarts::MAX_AHEAD.days} days") if at > now + Restarts::MAX_AHEAD
        end
        host = Hosts.get?(host_id) || raise ValidationError.new("host #{host_id} isn't connected")
        survey = Import.survey(host.id)
        chosen = picks.map do |pick|
          candidate = survey.candidates.find { |found| found.name == pick.name } || raise ValidationError.new("#{host.name} has no VM named #{pick.name} that Hot Dish could bring in")
          raise ValidationError.new("#{pick.name} can't come in yet: #{candidate.blockers.first}") unless candidate.ready?
          {candidate, pick.username.strip}
        end
        Import.add_pools(host.id, Import.pools(host.id, survey.candidates, chosen.map(&.[0].name)), actor)
        rows = [] of {Import::Candidate, Int64}
        begin
          chosen.each { |candidate, username| rows << {candidate, insert_import(host, candidate, username)} }
          names = rows.map(&.[0].name)
          names.each { |name| Locks.claim(host.id, name) }
          begin
            Jobs.enqueue("vm.import", host_id: host.id, actor: actor, params: {"vms" => names.join(", ")}, subject: Jobs::Subject.host(host.id, host.name)) do |reporter|
              run_imports(host, rows, actor, restart_at, reporter)
            ensure
              names.each { |name| Locks.release(host.id, name) }
            end
          rescue error
            names.each { |name| Locks.release(host.id, name) }
            raise error
          end
        rescue error
          rows.each { |entry| abort_create(entry[1]) }
          Audit.record("vm.import", actor, host.name, {"vms" => picks.map(&.name).join(", "), "error" => error.message.to_s}, Audit::Result::Failed)
          raise error
        end
      end

      private def self.run_imports(host : Host, rows : Array({Import::Candidate, Int64}), actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        failed = [] of String
        rows.each do |candidate, vm_id|
          reporter.check_cancelled!
          begin
            run_import(host, candidate, vm_id, actor, restart_at, reporter)
          rescue error : Jobs::Cancelled
            rows.each { |entry| abort_create(entry[1]) if Repo.find?(entry[1]).try(&.provisioning?) }
            raise error
          rescue error
            failed << candidate.name
            reporter.log("couldn't bring in #{candidate.name}, it's back the way it was: #{error.message}")
            abort_create(vm_id)
            Audit.record("vm.imported", actor, candidate.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          end
        end
        raise Error.new("couldn't bring in #{failed.join(", ")}") unless failed.empty?
      end

      private def self.run_import(host : Host, candidate : Import::Candidate, vm_id : Int64, actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        name = candidate.name
        reporter.phase("bringing in #{name}")
        fallback = host.import_domain(import_spec(host, candidate), reporter)
        Hotdish.db.writer.exec("UPDATE vms SET import_fallback = ? WHERE id = ?", fallback, vm_id)
        vm = Repo.find!(vm_id)
        addresses = IpPool.addresses_for(vm.id)
        guest_step(name, "add Hot Dish's SSH key", reporter) { add_panel_key(host, vm) }
        guest_step(name, "switch its network settings", reporter) { switch_network(host, vm, addresses, reporter) }
        protect(host, vm, reporter)
        IpPool.mark_reserved_used(vm.id)
        Repo.set_status(vm.id, "ready")
        refresh_guest_info(vm)
        Firewalls::Service.after_create(vm.id, reporter)
        Audit.record("vm.imported", actor, name, {"host" => host.name, "addresses" => addresses.map(&.address).join(", ")})
        if at = restart_at
          Restarts.store(vm.id, Math.max(at, Time.utc + 1.minute), actor)
          reporter.log("#{name} is in Hot Dish. It restarts onto Hot Dish's setup at #{at.to_utc.to_rfc3339}")
        else
          reporter.log("#{name} is in Hot Dish. Restart it from its page when it suits you, that moves it onto Hot Dish's setup")
        end
      end

      def self.import_fallback(vm_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT import_fallback FROM vms WHERE id = ?", vm_id, as: String?)
      end

      private def self.finish_import(host : Host, vm : VM, fallback : String, reporter : Jobs::Reporter) : Nil
        if host.domain(vm.name).try(&.state.up?)
          restart_domain(host, vm, reporter)
        else
          reporter.phase("starting #{vm.name}")
          host.power(vm.name, HostTypes::PowerAction::Start)
        end
        reporter.phase("waiting for #{vm.name} to come back on Hot Dish's setup")
        if agent_back?(host, vm.name)
          Hotdish.db.writer.exec("UPDATE vms SET import_fallback = NULL WHERE id = ?", vm.id)
          reporter.log("#{vm.name} came back on Hot Dish's setup, it's fully brought in")
          return
        end
        reporter.log("#{vm.name} didn't come back with its guest agent, putting its old setup back")
        host.import_revert(vm.name, fallback)
        Hotdish.db.writer.exec("UPDATE vms SET import_fallback = NULL WHERE id = ?", vm.id)
        protect(host, vm, reporter)
        raise Error.new("#{vm.name} didn't come back on Hot Dish's setup, so it's running the setup it came with again. Its console in Hot Dish won't work until that's sorted out")
      end

      private def self.agent_back?(host : Host, name : String) : Bool
        deadline = Time.instant + import_agent_wait
        loop do
          return true if host.agent_ping(name)
          return false if Time.instant >= deadline
          sleep poll_interval
        end
      rescue Host::Error
        false
      end

      private def self.protect(host : Host, vm : VM, reporter : Jobs::Reporter) : Nil
        addresses = IpPool.addresses_for(vm.id).map(&.address)
        guest_step(vm.name, "lock its traffic to its addresses", reporter) { host.set_ip_filter(vm.name, vm.mac, addresses) }
        limits = Limits.for(vm.id)
        guest_step(vm.name, "apply your speed limits", reporter) { host.set_vm_limits(vm.name, vm.mac, limits) } if host.sets_vm_limits? && !limits.none?
      end

      private def self.guest_step(name : String, what : String, reporter : Jobs::Reporter, & : -> _) : Nil
        yield
      rescue error : Error | Host::Error
        reporter.log("couldn't #{what} on #{name}, do it by hand: #{error.message}")
      end

      private def self.import_spec(host : Host, candidate : Import::Candidate) : HostTypes::ImportSpec
        name = candidate.name
        disks = candidate.look.disks.map_with_index do |disk, index|
          path = index == 0 ? Paths.disk(name) : Paths.data_disk(name, data_disk_name(disk))
          HostTypes::ImportDiskSpec.new(disk.target, path, disk.bytes)
        end
        HostTypes::ImportSpec.new(name, candidate.look.info.uuid, disks, Settings.bool("vm.watchdog"), HostDefaults.return_memory?(host.id))
      end

      private def self.data_disk_name(disk : HostTypes::ImportDisk) : String
        serial = disk.serial
        serial && serial.matches?(Backups::DomainXml::DATA_DISK_NAME) ? serial : disk.target
      end

      private def self.insert_import(host : Host, candidate : Import::Candidate, username : String) : Int64
        look = candidate.look
        image = candidate.image || raise ValidationError.new("#{candidate.name} has no operating system Hot Dish can manage")
        mac = candidate.mac || raise ValidationError.new("#{candidate.name} has no network card on the host's bridge")
        primary = look.disks.first
        report = {"os" => look.os_name, "disks" => look.disks.map(&.source), "notes" => candidate.notes, "addresses" => candidate.addresses}.to_json
        Hotdish.db.transaction do |conn|
          raise ValidationError.new("there's already a VM named #{candidate.name}") if conn.query_one?("SELECT 1 FROM vms WHERE name = ?", candidate.name, as: Int32)
          id = conn.exec(<<-SQL, host.id, candidate.name, look.info.uuid, mac, image.id, look.info.vcpus, look.info.max_memory_kb // 1024, gigabytes(primary.bytes), username, report).last_insert_id
            INSERT INTO vms (host_id, name, uuid, mac, image_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, username, origin, import_report)
            VALUES (?, ?, ?, ?, ?, 0, 1, ?, ?, ?, 'running', 'provisioning', ?, 'imported', ?)
            SQL
          CreatedWith.record(conn, id)
          Limits.store(conn, id, Limits.defaults)
          conn.exec("INSERT INTO backup_schedules (vm_id) VALUES (?)", id)
          look.disks.skip(1).each do |disk|
            conn.exec("INSERT INTO vm_disks (vm_id, name, target, size_gb, formatted) VALUES (?, ?, ?, ?, 1)", id, data_disk_name(disk), disk.target, gigabytes(disk.bytes))
          end
          candidate.bare_addresses.each_with_index do |address, index|
            row = conn.query_one?("SELECT i.id FROM ips i JOIN subnets s ON s.id = i.subnet_id WHERE s.host_id = ? AND i.address = ? AND i.state IN ('free', 'excluded')", host.id, address, as: Int64)
            raise ValidationError.new("#{address} isn't free on #{host.name} anymore, look again") unless row
            conn.exec("UPDATE ips SET state = 'reserved', vm_id = ?, is_primary = ?, updated_at = unixepoch() WHERE id = ?", id, index == 0 ? 1 : 0, row)
          end
          id
        end
      rescue error : SQLite3::Exception
        raise ValidationError.new("Hot Dish already has a VM with the name or network card of #{candidate.name}") if VMs.unique_violation?(error)
        raise error
      end

      private def self.gigabytes(bytes : Int64) : Int64
        Math.max(1_i64, (bytes + GIB - 1) // GIB)
      end

      private def self.add_panel_key(host : Host, vm : VM) : Nil
        raise Error.new("no login user was picked") if vm.username.empty?
        result = host.exec(vm.name, ["/bin/sh", "-c", ADD_KEY, "hotdish", vm.username], Keys.ssh_public_key, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end

      private def self.switch_network(host : Host, vm : VM, addresses : Array(IpPool::Address), reporter : Jobs::Reporter) : Nil
        profile = GuestOs.require!(vm, "switch its network settings")
        path = GuestOs.config_path(profile)
        dir = File.dirname(path)
        main = addresses.find(&.is_primary) || addresses.first? || raise Error.new("it has no addresses on record")
        reporter.phase("switching #{vm.name}'s network settings, the old ones go to #{dir}.hotdish-backup")
        run_guest(host, vm, ["/bin/sh", "-c", BACKUP_NETWORK, "hotdish", dir, File.basename(path)])
        write_network(host, vm, addresses)
        run_guest(host, vm, ["/bin/sh", "-c", CLOUD_INIT_NETWORK_OFF])
        apply_network(host, vm, reporter)
        return if wait_for_address(host, vm.name, main.address)
        run_guest(host, vm, ["/bin/sh", "-c", RESTORE_NETWORK, "hotdish", dir])
        GuestOs.apply_main(host, vm, profile, netplan_timeout)
        raise Error.new("#{vm.name} didn't answer on #{main.address} with the new settings, so its old ones are back")
      end

      private def self.run_guest(host : Host, vm : VM, argv : Array(String)) : Nil
        result = host.exec(vm.name, argv, nil, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end
    end
  end
end
