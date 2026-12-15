require "./args"
require "./client"
require "./credentials"
require "./prompt"
require "./rows"
require "./waiter"
require "./terminal_session"
require "../vms/password"

module Hotdish
  module CLI
    module ClientCommands
      def self.client : Client
        credentials = Credentials.resolve
        STDERR.puts "warning: other users can read #{Credentials.path}, run chmod 600 on it" if Credentials.insecure?
        Client.new(credentials.url, credentials.token)
      end

      def self.login(options : Args::Login) : Int32
        url = Client.parse_url(options.url).to_s
        token = options.token_stdin ? Prompt.stdin_line : Prompt.secret("api token (make one in the panel under Settings, API tokens): ")
        raise UsageError.new("you need to give an api token") if token.strip.empty?
        candidate = Client.new(url, token.strip)
        candidate.get("/api/v1/vms")
        Credentials.new(url, token.strip).save
        puts "logged in to #{url}, credentials saved in #{Credentials.path}"
        0
      end

      def self.vm_list(options : Args::VMList) : Int32
        show(client.get("/api/v1/vms"), options.json) { |json| Rows.vms(json) }
      end

      def self.vm_create(options : Args::VMCreate) : Int32
        return MediaCommands.vm_create_iso(options) if options.iso
        body = {
          "name"      => JSON::Any.new(options.name),
          "baseline"  => JSON::Any.new(options.baseline),
          "protected" => JSON::Any.new(options.protected),
        }
        options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
        options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
        options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
        options.address.try { |value| body["address"] = JSON::Any.new(value) }
        options.address6.try { |value| body["address6"] = JSON::Any.new(value) }
        options.ip_version.try { |value| body["ip_version"] = JSON::Any.new(value) }
        options.extra_ipv4.try { |value| body["extra_ipv4"] = JSON::Any.new(value.to_i64) }
        options.extra_ipv6.try { |value| body["extra_ipv6"] = JSON::Any.new(value.to_i64) }
        body["extra_addresses"] = JSON::Any.new(options.extra_addresses.map { |value| JSON::Any.new(value) }) unless options.extra_addresses.empty?
        options.image.try { |value| body["image"] = JSON::Any.new(value) }
        options.os.try { |value| body["os"] = JSON::Any.new(value) }
        body["scripts"] = JSON::Any.new(options.scripts.map { |value| JSON::Any.new(value) }) unless options.scripts.empty?
        options.ssh_keys.try { |names| body["ssh_keys"] = JSON::Any.new(names.map { |value| JSON::Any.new(value) }) }
        body["firewalls"] = JSON::Any.new(options.firewalls.map { |value| JSON::Any.new(value) }) unless options.firewalls.empty?
        body["private_networks"] = JSON::Any.new(options.private_networks.map { |value| JSON::Any.new(value) }) unless options.private_networks.empty?
        options.host.try { |value| body["host"] = JSON::Any.new(value) }
        options.password.try { |source| body.merge!(password_body(source)) }
        body["ssh_password"] = JSON::Any.new(true) if options.ssh_password
        api = client
        response = api.post("/api/v1/vms", body)
        if generated = response["password"]?.try(&.as_s?)
          if !options.json
            puts "password for #{options.name}: #{generated}"
            puts "copy it now, hot dish only shows it once"
          elsif options.wait
            STDERR.puts "password for #{options.name}: #{generated}"
          end
        end
        job_result(api, response, options.wait, options.json, "creating #{options.name}")
      end

      def self.vm_password(options : Args::VMPassword) : Int32
        path = "/api/v1/vms/#{URI.encode_path_segment(options.name)}/password"
        response = if options.source == "remove"
                     client.post("#{path}/remove")
                   else
                     client.post(path, password_body(options.source))
                   end
        if options.json
          puts response.to_pretty_json
        elsif generated = response["password"]?.try(&.as_s?)
          puts "new password for #{options.name}: #{generated}"
          puts "copy it now, hot dish only shows it once"
        else
          puts options.source == "remove" ? "removed the password on #{options.name}, only ssh keys can log in now" : "changed the password on #{options.name}"
        end
        0
      end

      def self.password_body(source : String) : Hash(String, JSON::Any)
        case source
        when "generate"
          {"generate_password" => JSON::Any.new(true)}
        when "hash-stdin"
          hash = Prompt.stdin_line.strip
          {"password_hash" => JSON::Any.new(local_check { Hotdish::VMs::Password.check_hash!(hash) })}
        else
          password = source == "stdin" ? Prompt.stdin_line : prompt_password
          {"password_hash" => JSON::Any.new(local_check { Hotdish::VMs::Password.hash(password) })}
        end
      end

      def self.prompt_password : String
        raise Failure.new("there's no terminal to ask on, so use --password-stdin or --generate-password") unless STDIN.tty?
        Prompt.confirmed_secret("password for the vm's user: ")
      end

      private def self.local_check(& : -> String) : String
        yield
      rescue error : Hotdish::VMs::ValidationError
        raise Failure.new(error.message.to_s)
      end

      def self.vm_power(options : Args::VMPower) : Int32
        api = client
        name = URI.encode_path_segment(options.name)
        case options.action
        when "delete"
          confirm_delete(options)
          response = api.post("/api/v1/vms/#{name}/delete", {"confirm_name" => options.name})
        when "stop"
          response = api.post("/api/v1/vms/#{name}/#{options.force ? "force-off" : "stop"}")
        else
          response = api.post("/api/v1/vms/#{name}/#{options.action}")
        end
        job_result(api, response, options.wait, options.json, "#{options.action} #{options.name}")
      end

      def self.vm_resize(options : Args::VMResize) : Int32
        body = {"restart" => JSON::Any.new(options.restart)}
        options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
        options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
        options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
        api = client
        job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(options.name)}/resize", body), options.wait, options.json, "resize #{options.name}")
      end

      def self.vm_limits(options : Args::VMLimits) : Int32
        api = client
        path = "/api/v1/vms/#{URI.encode_path_segment(options.name)}/limits"
        response = if options.values.empty? && !options.none
                     api.get(path)
                   else
                     body = options.values.transform_values { |value| JSON::Any.new(value) }
                     body["none"] = JSON::Any.new(true) if options.none
                     api.post(path, body)
                   end
        if options.json
          puts response.to_pretty_json
          return 0
        end
        limits = response["limits"]
        Args::LIMIT_FLAGS.each do |flag, (key, help)|
          value = limits[key]?.try(&.as_i64?) || 0_i64
          puts "#{flag}: #{value == 0 ? "no limit" : value.to_s} (#{help})"
        end
        0
      end

      def self.vm_config(options : Args::VMConfig) : Int32
        api = client
        path = "/api/v1/vms/#{URI.encode_path_segment(options.name)}/config"
        response = if options.cpu_mode.nil? && options.watchdog.nil? && options.autostart.nil? && options.return_memory.nil? && options.numa_node.nil? && options.numa_strict.nil?
                     api.get(path)
                   else
                     body = {} of String => JSON::Any
                     options.cpu_mode.try { |value| body["cpu_mode"] = JSON::Any.new(value) }
                     options.watchdog.try { |value| body["watchdog"] = JSON::Any.new(value) }
                     options.autostart.try { |value| body["autostart"] = JSON::Any.new(value) }
                     options.return_memory.try { |value| body["return_memory"] = JSON::Any.new(value) }
                     options.numa_node.try { |value| body["numa_node"] = JSON::Any.new(value) }
                     options.numa_strict.try { |value| body["numa_strict"] = JSON::Any.new(value) }
                     api.post(path, body)
                   end
        if options.json
          puts response.to_pretty_json
          return 0
        end
        puts Rows.vm_config(options.name, response)
        0
      end

      def self.vm_dns(options : Args::VMDns) : Int32
        api = client
        name = URI.encode_path_segment(options.name)
        if options.servers.empty? && !options.range
          response = api.get("/api/v1/vms/#{name}/config")
          if options.json
            puts response.to_pretty_json
          else
            puts Rows.vm_dns(options.name, response)
          end
          return 0
        end
        body = {"dns" => JSON::Any.new(options.servers.map { |server| JSON::Any.new(server) })}
        job_result(api, api.post("/api/v1/vms/#{name}/dns", body), options.wait, options.json, "change dns servers on #{options.name}")
      end

      def self.vm_restart(options : Args::VMRestart) : Int32
        api = client
        name = URI.encode_path_segment(options.name)
        if options.cancel
          response = api.post("/api/v1/vms/#{name}/restart/cancel")
          puts(options.json ? response.to_pretty_json : "cancelled the scheduled restart of #{options.name}")
          return 0
        end
        if at = options.at
          response = api.post("/api/v1/vms/#{name}/restart", {"at" => JSON::Any.new(at)})
          if options.json
            puts response.to_pretty_json
          else
            run_at = response["restart"]["run_at"].as_i64
            puts "#{options.name} will restart at #{Time.unix(run_at).to_local.to_s("%Y-%m-%d %H:%M %Z")}"
          end
          return 0
        end
        job_result(api, api.post("/api/v1/vms/#{name}/restart"), options.wait, options.json, "restart #{options.name}")
      end

      def self.vm_ip(options : Args::VMIP) : Int32
        api = client
        body = {"address" => options.address}
        options.family.try { |family| body["family"] = family.to_s }
        job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(options.name)}/ip", body), options.wait, options.json, "change ip for #{options.name}")
      end

      def self.vm_move(options : Args::VMMove) : Int32
        api = client
        name = URI.encode_path_segment(options.name)
        to = options.to
        unless to
          return show(api.get("/api/v1/vms/#{name}/move"), options.json) { |json| Rows.move_destinations(json) }
        end
        query = {"host" => to}
        options.address.try { |value| query["address"] = value }
        check = api.get("/api/v1/vms/#{name}/move/check", query)
        plan = check["plan"]? || check
        ready = plan["problems"]?.try(&.as_a?).try(&.empty?) || false
        if options.json && (options.check || !ready)
          puts check.to_pretty_json
          return ready ? 0 : 1
        end
        puts Rows.move_plan(plan) unless options.json
        return(ready ? 0 : 1) if options.check || !ready
        if plan["manual_network"]?.try(&.as_bool?) && !options.network_by_hand
          raise Failure.new("hot dish can't write the new address into #{options.name}, so it won't be reachable after the move until you set the address from its console. run it again with --network-by-hand if that's fine")
        end
        confirm_move(options)
        body = {"host" => JSON::Any.new(to), "confirm_name" => JSON::Any.new(options.name), "force_off" => JSON::Any.new(options.force_off), "network_by_hand" => JSON::Any.new(options.network_by_hand)}
        plan["address"]?.try(&.as_s?).try { |value| body["address"] = JSON::Any.new(value) }
        job_result(api, api.post("/api/v1/vms/#{name}/move", body), options.wait, options.json, "moving #{options.name} to #{plan["target_name"]?.try(&.as_s?) || to}")
      end

      def self.confirm_move(options : Args::VMMove) : Nil
        return if options.yes
        raise Failure.new("there's no terminal to ask on, so moving needs --yes") unless STDIN.tty?
        typed = Prompt.line("type #{options.name} to move it: ")
        raise Failure.new("that isn't the vm's name, nothing was moved") unless typed.strip == options.name
      end

      def self.vm_exec(options : Args::VMExec) : Int32
        response = client.post("/api/v1/vms/#{URI.encode_path_segment(options.name)}/exec", {"command" => options.command})
        if options.json
          puts response.to_pretty_json
        else
          STDOUT.print response["stdout"]?.try(&.as_s?) || ""
          STDERR.print response["stderr"]?.try(&.as_s?) || ""
        end
        exec_exit_code(response, options.json)
      end

      def self.exec_exit_code(response : JSON::Any, raw : Bool) : Int32
        code = (response["exit_code"]?.try(&.as_i?) || 0).clamp(0, 255)
        return code unless response["timed_out"]?.try(&.as_bool?)
        STDERR.puts "the command ran out of time and was stopped" unless raw
        code == 0 ? 124 : code
      end

      def self.vm_ssh(options : Args::VMSession) : Int32
        TerminalSession.run(client, options.name, "ssh")
      end

      def self.vm_console(options : Args::VMSession) : Int32
        TerminalSession.run(client, options.name, "serial")
      end

      def self.vm_rescue(options : Args::VMRescue) : Int32
        api = client
        path = "/api/v1/vms/#{URI.encode_path_segment(options.name)}/rescue"
        case options.action
        when "show"
          return show(api.get(path), options.json) { |json| rescue_text(options.name, json) }
        when "enter"
          response = api.post(path, {"stop" => options.stop})
          label = "booting #{options.name} into rescue mode"
        when "boot"
          response = api.post("#{path}/boot")
          label = "booting #{options.name} into rescue mode again"
        else
          response = api.post("#{path}/leave")
          label = "taking #{options.name} out of rescue mode"
        end
        code = job_result(api, response, options.wait, options.json, label)
        if code == 0 && options.wait && !options.json && options.action.in?("enter", "boot")
          puts rescue_text(options.name, api.get(path))
        end
        code
      end

      def self.vm_disk(options : Args::VMDisk) : Int32
        api = client
        path = "/api/v1/vms/#{URI.encode_path_segment(options.name)}/disks"
        disk = options.disk
        if options.action == "list" || disk.nil?
          return show(api.get(path), options.json) { |json| disks_text(options.name, json) }
        end
        disk_path = "#{path}/#{URI.encode_path_segment(disk)}"
        response = case options.action
                   when "add"    then api.post(path, {"name" => disk, "size_gb" => options.size_gb})
                   when "grow"   then api.post("#{disk_path}/grow", {"size_gb" => options.size_gb})
                   when "format" then api.post("#{disk_path}/format")
                   else
                     unless options.yes
                       raise Failure.new("there's no terminal to ask on, so removing a disk needs --yes") unless STDIN.tty?
                       typed = Prompt.line("removing #{disk} erases everything on it. type #{disk} to remove it: ")
                       raise Failure.new("that isn't the disk's name, nothing was removed") unless typed.strip == disk
                     end
                     api.post("#{disk_path}/remove", {"confirm_name" => disk})
                   end
        if options.json
          puts response.to_pretty_json
        elsif message = response["message"]?.try(&.as_s?)
          puts message
        else
          puts "removed #{disk} from #{options.name}"
        end
        0
      end

      def self.disks_text(name : String, json : JSON::Any) : String
        disks = json["disks"]?.try(&.as_a?) || [] of JSON::Any
        return "#{name} has no extra disks" if disks.empty?
        lines = ["extra disks on #{name}"]
        disks.each do |disk|
          where = if disk["waiting_for_start"]?.try(&.as_bool?)
                    "appears after the next start"
                  elsif mount = disk["mount_point"]?.try(&.as_s?)
                    "mounted at #{mount}"
                  else
                    "not formatted by hot dish yet"
                  end
          lines << "#{disk["name"]} #{disk["size_gb"]} GB, #{disk["by_id"]}, #{where}"
        end
        lines.join('\n')
      end

      def self.rescue_text(name : String, json : JSON::Any) : String
        info = json["rescue"]? || json
        return "#{name} isn't in rescue mode\nto boot it into rescue mode, run: hotdish vm rescue enter #{name} --stop" unless info["active"]?.try(&.as_bool?)
        phase = info["phase"]?.try(&.as_s?) || "unknown"
        lines = ["#{name} is in rescue mode (#{phase})"]
        info["error"]?.try(&.as_s?).try { |error| lines << "last problem: #{error}" }
        if phase == "ready"
          user = info["username"]?.try(&.as_s?) || "ubuntu"
          password = info["password"]?.try(&.as_s?) || "-"
          disk = info["disk"]?.try(&.as_s?) || "/dev/vdb"
          mount = info["mount"]?.try(&.as_s?) || info["partition"]?.try(&.as_s?).try { |partition| "sudo mount #{partition} /mnt" }
          lines << "open the console with hotdish vm console #{name} and log in as #{user}, password #{password}"
          if mount
            lines << "#{name}'s own disk shows up as #{disk}. check it with lsblk -f #{disk}, then mount it with: #{mount}"
          else
            lines << "#{name}'s own disk shows up as #{disk}. run lsblk -f #{disk} to find the partition with its system on it, then mount that on /mnt"
          end
          lines << "make your fixes, then unmount with: sudo umount -R /mnt"
        end
        lines << "when you're done, run: hotdish vm rescue leave #{name}"
        lines.join('\n')
      end

      def self.backup_now(options : Args::BackupNow) : Int32
        api = client
        job_result(api, api.post("/api/v1/vms/#{URI.encode_path_segment(options.name)}/backups"), options.wait, options.json, "backing up #{options.name}")
      end

      def self.backup_list(options : Args::BackupList) : Int32
        show(client.get("/api/v1/vms/#{URI.encode_path_segment(options.name)}/backups"), options.json) { |json| Rows.backups(json) }
      end

      def self.backup_restore(options : Args::BackupRestore) : Int32
        api = client
        if name = options.as_name
          body = {"mode" => "new", "as" => name}
          options.host.try { |host| body["host"] = host }
          options.address.try { |address| body["address"] = address }
          label = "restoring backup #{options.id} as #{name}#{options.host.try { |host| " on #{host}" }}"
        else
          confirm = options.confirm || ask_vm_name
          body = {"mode" => "in_place", "confirm" => confirm}
          label = "restoring backup #{options.id} over #{confirm}"
        end
        job_result(api, api.post("/api/v1/backups/#{options.id}/restore", body), options.wait, options.json, label)
      end

      def self.ask_vm_name : String
        raise Failure.new("there's no terminal to ask on. restoring in place overwrites the vm's disk, so pass --confirm <vm-name>") unless STDIN.tty?
        Prompt.line("this replaces the vm's current disk with the backup. type the vm's name to continue: ").strip
      end

      def self.snapshot_schedule(options : Args::SnapshotSchedule) : Int32
        api = client
        name = options.name.not_nil!
        path = "/api/v1/vms/#{URI.encode_path_segment(name)}/snapshot-schedule"
        response = if options.reset
                     api.post("#{path}/reset", {} of String => String)
                   elsif options.changes.empty?
                     api.get(path)
                   else
                     overrides = {} of String => String
                     api.get(path)["overrides"]?.try(&.as_h?).try &.each do |key, value|
                       raw = value.raw
                       overrides[key] = raw.to_s unless raw.nil?
                     end
                     options.changes.each { |key, value| value == "default" ? overrides.delete(key) : (overrides[key] = value) }
                     api.post(path, overrides)
                   end
        show(response, options.json) { |json| Rows.snapshot_schedule(json, name) }
      end

      def self.snapshot_defaults(options : Args::SnapshotSchedule) : Int32
        api = client
        path = "/api/v1/defaults/snapshots"
        response = options.changes.empty? ? api.get(path) : api.post(path, options.changes)
        show(response, options.json) { |json| Rows.snapshot_defaults(json) }
      end

      def self.ip_list(options : Args::IPList) : Int32
        show(client.get("/api/v1/ips"), options.json) { |json| Rows.addresses(json) }
      end

      def self.host_list(options : Args::HostList) : Int32
        show(client.get("/api/v1/hosts"), options.json) { |json| Rows.hosts(json) }
      end

      def self.host_set(options : Args::HostSet) : Int32
        body = {} of String => JSON::Any
        options.new_vms.try { |value| body["accepts_new_vms"] = JSON::Any.new(value) }
        options.return_memory.try { |value| body["return_memory"] = JSON::Any.new(value) }
        options.cpu_mode.try { |value| body["cpu_mode"] = JSON::Any.new(value == "default" ? "" : value) }
        response = client.patch("/api/v1/hosts/#{URI.encode_path_segment(options.name)}", body)
        if options.json
          puts response.to_pretty_json
          return 0
        end
        options.new_vms.try { |on| puts on ? "#{options.name} will get new vms" : "#{options.name} won't get new vms, the ones already on it keep running" }
        options.return_memory.try { |on| puts on ? "new vms on #{options.name} will give freed memory back, existing vms keep their own setting" : "new vms on #{options.name} will hold memory until they stop, existing vms keep their own setting" }
        options.cpu_mode.try { |mode| puts mode == "default" ? "new vms on #{options.name} get the cpu model from the defaults page" : "new vms on #{options.name} get #{mode}, existing vms keep theirs" }
        0
      end

      def self.host_join_command(options : Args::HostJoinCommand) : Int32
        body = {"tailscale" => options.tailscale, "create_bridge" => options.bridge} of String => String | Bool
        options.name.try { |value| body["name"] = value }
        response = client.post("/api/v1/hosts/join", body)
        if options.json
          puts response.to_pretty_json
          return 0
        end
        puts response["command"].as_s
        STDERR.puts "run that on the new host. it works once and expires after an hour"
        address = response["address"].as_s
        agent = response["agent_url"].as_s
        STDERR.puts address == agent ? "the host has to reach #{address}" : "the host has to reach #{address} and #{agent}"
        response["note"]?.try(&.as_s?).try { |note| STDERR.puts note }
        0
      end

      def self.audit(options : Args::Audit) : Int32
        query = {"since" => options.since}
        options.limit.try { |value| query["limit"] = value.to_s }
        show(client.get("/api/v1/audit", query), options.json) { |json| Rows.audit(json) }
      end

      def self.show(json : JSON::Any, raw : Bool, & : JSON::Any -> String) : Int32
        if raw
          puts json.to_pretty_json
        else
          puts yield(json)
        end
        0
      end

      def self.job_id(response : JSON::Any) : Int64?
        response["job_id"]?.try(&.as_i64?) || response["job"]?.try { |job| job["id"]?.try(&.as_i64?) }
      end

      def self.job_result(api : Client, response : JSON::Any, wait : Bool, raw : Bool, label : String) : Int32
        id = job_id(response)
        if raw && !wait
          puts response.to_pretty_json
          return 0
        end
        unless id
          puts "done: #{label}" unless raw
          puts response.to_pretty_json if raw
          return 0
        end
        puts "#{label}, job #{id}" unless raw
        return 0 unless wait
        waiter = Waiter.new(api, id, raw ? STDERR : STDOUT)
        succeeded = waiter.run
        puts (waiter.job || response).to_pretty_json if raw
        succeeded ? 0 : 1
      end

      def self.confirm_delete(options : Args::VMPower) : Nil
        return if options.yes
        raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
        typed = Prompt.line("type #{options.name} to delete it: ")
        raise Failure.new("that isn't the vm's name, nothing was deleted") unless typed.strip == options.name
      end
    end
  end
end
