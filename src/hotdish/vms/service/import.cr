require "../guest_scripts/ssh_keys"
require "json"
require "../service"
require "../restarts"
require "./guest"
require "./take_network"
require "../import"
require "../guest_os"
require "../../backups/domain_xml"
require "../../paths"

module Hotdish
  module VMs
    module Service
      record ImportPick, name : String, username : String

      GIB = 1024_i64 * 1024 * 1024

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
        added = Import.add_pools(host.id, Import.pools(host.id, survey.candidates, chosen.map(&.[0].name)), actor)
        rows = [] of {Import::Candidate, Int64}
        begin
          chosen.each { |candidate, username| rows << {candidate, insert_import(host, candidate, username)} }
          names = rows.map(&.[0].name)
          names.each { |name| Locks.claim(host.id, name) }
          begin
            params = {"vms" => names.join(", ")}
            restart_at.try { |at| params["restart_at"] = at.to_unix.to_s }
            params["pools"] = added.join(",") unless added.empty?
            Jobs.enqueue("vm.import", host_id: host.id, actor: actor, params: params, subject: Jobs::Subject.host(host.id, host.name)) do |reporter|
              begin
                run_imports(host, rows, actor, restart_at, reporter)
              ensure
                drop_import_pools(added, actor, reporter)
              end
            ensure
              names.each { |name| Locks.release(host.id, name) }
            end
          rescue error
            names.each { |name| Locks.release(host.id, name) }
            raise error
          end
        rescue error
          rows.each { |entry| abort_create(entry[1]) }
          Import.drop_unused_pools(added, actor)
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
            raise error
          rescue error
            failed << candidate.name
            reporter.log("couldn't bring in #{candidate.name}: #{error.message}")
            abort_create(vm_id)
            Audit.record("vm.imported", actor, candidate.name, {"error" => error.message.to_s}, Audit::Result::Failed)
          end
        end
        raise Error.new("couldn't bring in #{failed.join(", ")}") unless failed.empty?
      rescue error : Jobs::Cancelled
        rows.each { |entry| abort_create(entry[1]) if Repo.find?(entry[1]).try(&.provisioning?) }
        raise error
      end

      private def self.run_import(host : Host, candidate : Import::Candidate, vm_id : Int64, actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        reporter.phase("bringing in #{candidate.name}")
        take_over(vm_id, host.import_domain(import_spec(host, candidate), reporter))
        settle_in(host, Repo.find!(vm_id), actor, restart_at, reporter)
      end

      private def self.take_over(vm_id : Int64, fallback : String) : Nil
        Hotdish.db.transaction do |conn|
          conn.exec("UPDATE vms SET import_fallback = ?, status = 'ready', updated_at = unixepoch() WHERE id = ?", fallback, vm_id)
          conn.exec("UPDATE ips SET state = 'used', updated_at = unixepoch() WHERE vm_id = ? AND state = 'reserved'", vm_id)
        end
      end

      private def self.settle_in(host : Host, vm : VM, actor : Audit::Actor, restart_at : Time?, reporter : Jobs::Reporter) : Nil
        name = vm.name
        guest_step(name, "add Hot Dish's SSH key", reporter) { add_panel_key(host, vm) }
        Repo.publish_state(vm.id)
        refresh_guest_info(vm)
        Audit.record("vm.imported", actor, name, {"host" => host.name, "addresses" => IpPool.addresses_for(vm.id).map(&.address).join(", ")})
        reporter.log("#{name} keeps its own network settings, take them over from its Network tab if you want hot dish to run them")
        if at = restart_at
          Restarts.store(vm.id, Math.max(at, Time.utc + 1.minute), actor)
          reporter.log("#{name} is in Hot Dish. It restarts onto Hot Dish's setup at #{at.to_utc.to_rfc3339}")
        else
          reporter.log("#{name} is in Hot Dish. It runs fine as it is. A restart whenever it suits you moves it onto Hot Dish's setup")
        end
      rescue error
        Log.warn(exception: error) { "couldn't finish bringing in #{vm.name}: #{error.message}" }
        reporter.log("#{vm.name} is in Hot Dish, but a finishing step didn't work: #{error.message}")
      end

      def self.resume_import(job : Jobs::Job, reporter : Jobs::Reporter, outcome : Jobs::Resume::Outcome) : Nil
        host = Hosts.get(job.host_id)
        fallback = outcome.value.try(&.as_s?)
        restart_at = job_params(job)["restart_at"]?.try(&.to_i64?).try { |seconds| Time.unix(seconds) }
        if fallback && (vm = unfinished_imports(job).find { |entry| entry.uuid.try { |uuid| fallback.includes?(uuid) } })
          take_over(vm.id, fallback)
          settle_in(host, Repo.find!(vm.id), job.audit_actor, restart_at, reporter)
        end
        left = settle_import(job, reporter)
        outcome.error.try { |error| raise error }
        raise Error.new("the panel restarted before it got to #{left.join(", ")}, so bring #{left.size == 1 ? "it" : "them"} in again") unless left.empty?
      end

      def self.settle_import(job : Jobs::Job, reporter : Jobs::Reporter) : Array(String)
        names = unfinished_imports(job).map do |vm|
          abort_create(vm.id)
          Audit.record("vm.imported", job.audit_actor, vm.name, {"error" => "the panel restarted", "job_id" => job.id.to_s}, Audit::Result::Failed)
          vm.name
        end
        pools = (job_params(job)["pools"]? || "").split(',').compact_map(&.to_i64?)
        drop_import_pools(pools, job.audit_actor, reporter)
        unless names.empty?
          reporter.log("#{names.join(", ")} didn't make it into Hot Dish, so bring #{names.size == 1 ? "it" : "them"} in again. If the host says a disk file already exists, check which files the VM uses before you delete anything")
        end
        names
      end

      def self.clear_stranded_imports(before : Int64) : Nil
        ids = Hotdish.db.reader.query_all(<<-SQL, before, as: Int64)
          SELECT id FROM vms
          WHERE origin = 'imported' AND status = 'provisioning' AND created_at < ?
            AND NOT EXISTS (SELECT 1 FROM jobs WHERE jobs.kind = 'vm.import' AND jobs.host_id = vms.host_id AND jobs.status IN ('queued', 'running'))
          SQL
        ids.each { |id| abort_create(id) }
        Log.info { "cleared #{ids.size} unfinished #{ids.size == 1 ? "import" : "imports"}, look at the host again to bring them in" } unless ids.empty?
      end

      private def self.drop_import_pools(ids : Array(Int64), actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        dropped = Import.drop_unused_pools(ids, actor)
        reporter.log("removed the address #{dropped.size == 1 ? "pool" : "pools"} #{dropped.join(", ")} that no VM ended up using") unless dropped.empty?
      end

      private def self.unfinished_imports(job : Jobs::Job) : Array(VM)
        names = import_names(job)
        Repo.all.select { |vm| vm.host_id == job.host_id && vm.provisioning? && names.includes?(vm.name) }
      end

      def self.import_names(job : Jobs::Job) : Array(String)
        (job_params(job)["vms"]? || "").split(", ").reject(&.empty?)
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
          lost = nil
          begin
            return true if host.agent_ping(name)
          rescue error : Host::Error
            lost = error
          end
          if Time.instant >= deadline
            return false unless lost
            raise Error.new("Hot Dish lost contact with #{host.name} while it waited for #{name}, so nothing was undone. Restart #{name} from its page once #{host.name} is back: #{lost.message}")
          end
          sleep poll_interval
        end
      end

      private def self.import_spec(host : Host, candidate : Import::Candidate) : HostTypes::ImportSpec
        name = candidate.name
        disks = candidate.look.disks.map_with_index do |disk, index|
          path = index == 0 ? Paths.disk(name) : Paths.data_disk(name, data_disk_name(disk))
          HostTypes::ImportDiskSpec.new(disk.target, path, disk.bytes, disk.in_place ? disk.source : nil)
        end
        HostTypes::ImportSpec.new(name, candidate.look.info.uuid, disks, Settings.bool("vm.watchdog"), HostDefaults.return_memory?(host.id), Settings.int("vm.import_copy_mib").to_i)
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
            INSERT INTO vms (host_id, name, uuid, mac, image_id, baseline, protected, vcpus, ram_mb, disk_gb, desired_state, status, username, origin, import_report, network_managed)
            VALUES (?, ?, ?, ?, ?, 0, 1, ?, ?, ?, 'running', 'provisioning', ?, 'imported', ?, 0)
            SQL
          CreatedWith.record(conn, id)
          Limits.store(conn, id, HostTypes::VmLimits.new)
          conn.exec(Backups::Schedule::INSERT_SQL, id)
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
        result = host.exec(vm.name, ["/bin/sh", "-c", GuestScripts::SSHKeys::ADD_PANEL_KEY, "hotdish", vm.username], Keys.ssh_public_key, 30.seconds)
        raise Error.new(result.stderr.strip.presence || "exit #{result.exit_code}") unless result.success?
      end
    end
  end
end
