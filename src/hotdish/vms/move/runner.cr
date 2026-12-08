require "../move"
require "../limits"
require "../service/config"

module Hotdish
  module VMs
    module Move
      class Runner
        @placed = false
        @started = false
        @was_running = false
        @firewall : Array(HostTypes::FirewallRule)? = nil
        @mac : String
        @uuid : String? = nil
        @old_addresses : Array(String)
        @files : Array(String)? = nil
        @data_drives = 0
        @manual = false

        def initialize(@move_id : Int64, @vm : VM, @source : Host, @target : Host, @address : IpPool::Address, @links : Array(String), @force_off : Bool, @actor : Audit::Actor, @reporter : Jobs::Reporter, @address6 : IpPool::Address? = nil, @extras : Array(IpPool::Address) = [] of IpPool::Address)
          @mac = (@address.provider_mac || @vm.mac).downcase
          fresh = new_addresses
          @old_addresses = IpPool.addresses_for(@vm.id).map(&.address).reject { |entry| fresh.includes?(entry) }
        end

        private def new_entries : Array(IpPool::Address)
          list = [@address]
          @address6.try { |lead| list << lead }
          list.concat(@extras)
          list
        end

        private def new_addresses : Array(String)
          new_entries.map(&.address)
        end

        private def address_words : String
          words = new_addresses
          return words.first if words.size == 1
          "#{words[0...-1].join(", ")} and #{words.last}"
        end

        def name : String
          @vm.name
        end

        def run : Nil
          Locks.claim(@target.id, name)
          gate = Gate.for(@target.id)
          acquired = false
          begin
            gate.acquire(@reporter, @target.name)
            acquired = true
            begin
              before_switch
            rescue error
              roll_back(error)
              raise error
            end
            after_switch
          ensure
            gate.release if acquired
            Locks.release(@target.id, name)
          end
        end

        private def details : Hash(String, String)
          result = {"from" => @source.name, "to" => @target.name, "address" => @address.address}
          @address6.try { |extra| result["ipv6"] = extra.address }
          result["extra"] = @extras.map(&.address).join(", ") unless @extras.empty?
          result
        end

        private def before_switch : Nil
          @reporter.check_cancelled!
          @reporter.phase("checking #{@target.name}")
          @target.move_info
          raise Error.new("#{@target.name} already has a VM named #{name}") if @target.domain(name)
          keys = Move.issue_keys.call
          token = Random::Secure.urlsafe_base64(32)
          info = @source.domain(name) || raise Error.new("#{name} isn't on #{@source.name} anymore")
          @was_running = !info.state.shut_off?
          Moving.mark_was_running(@move_id, @was_running)
          if @was_running
            shut_down
          else
            @reporter.log("#{name} is already off, so it stays off on #{@target.name}")
          end
          @reporter.check_cancelled!
          disk = @source.move_source(name)
          data_disks = Hotdish.db.reader.query_all("SELECT name FROM vm_disks WHERE vm_id = ? ORDER BY name", @vm.id, as: String)
          if disk.layered? || !data_disks.empty?
            {@source, @target}.each do |host|
              raise Error.new(Move.disks_update_message(host.name)) unless Move.supports_disks?(host)
            end
          end
          problems = Move.source_problems(name, disk, data_disks)
          raise Error.new(problems.first) unless problems.empty?
          unless disk.files.empty?
            @files = disk.files.map(&.name)
            @data_drives = disk.files.map(&.drive).uniq.size - 1
          end
          copy(disk, keys, token)
          @reporter.check_cancelled!
          entries = VmDns.apply(new_entries, VmDns.for(@vm.id))
          lead6 = @address6 ? entries[1] : nil
          network = Networking.network_spec(Service.bridge_for(@target), @mac, entries[0], lead6, entries[(lead6 ? 2 : 1)..])
          raise Error.new(@target.ipv6_update_message) if network.uses_ipv6? && !@target.ipv6?
          network = Vlans.network_for(@target, network, @address.vlan, @reporter)
          Networking.prepare_ipv6(@target, network, @reporter)
          @reporter.phase("setting up #{name} on #{@target.name}")
          kind, config = guest_config
          @placed = true
          @uuid = @target.move_place(HostTypes::MovePlace.new(name, disk.xml, network, config, @vm.vcpus, @vm.ram_mb, @vm.uuid, disk.bytes, disk.virtual_bytes, kind, disk.files, disk.snapshots))
          @target.set_ip_filter(name, @mac, network.addresses) if network.uses_ipv6? || network.addresses.size > 1
          @reporter.log("#{name} is set up on #{@target.name} with #{address_words}")
          @reporter.log("kept #{disk.snapshots.size} #{disk.snapshots.size == 1 ? "snapshot" : "snapshots"}: #{disk.snapshots.map(&.name).join(", ")}") unless disk.snapshots.empty?
          apply_firewall
          if @was_running
            @reporter.check_cancelled!
            @reporter.phase("starting #{name} on #{@target.name}")
            @started = true
            Moving.mark_started(@move_id)
            @target.power(name, HostTypes::PowerAction::Start)
            @manual ? wait_until_running : wait_until_up
          end
          @reporter.phase("switching #{name} over to #{@target.name}")
          switch
        end

        private def guest_config : {String, String}
          profile = GuestOs.profile_for(@vm)
          unless profile
            @manual = true
            @reporter.log("Hot Dish doesn't know how #{name}'s network is set up inside the VM, so it can't write the new address into it. #{manual_settings}")
            return {"none", ""}
          end
          kind = profile.network_manager? ? OsProfiles::NETWORK_MANAGER : OsProfiles::NETPLAN
          if kind != OsProfiles::NETPLAN && !@target.supports?("os_profiles")
            raise Error.new("update #{@target.name} first, its agent is too old to set up anything but Ubuntu and Debian networking. Then move #{name}")
          end
          {kind, GuestOs.render_main(profile, @mac, new_entries, VmDns.for(@vm.id))}
        end

        def manual_settings : String
          parts = ["Set these from #{name}'s Console after the move: address #{@address.address}/#{@address.prefix}"]
          parts << "gateway #{@address.gateway}" unless @address.gateway.empty?
          parts << "DNS #{@address.dns.join(", ")}" unless @address.dns.empty?
          parts << "MAC address #{@mac}"
          @address6.try { |extra| parts << "and IPv6 address #{extra.address}/#{extra.prefix} with gateway #{extra.gateway}" }
          @extras.each { |extra| parts << "plus #{extra.address}/#{extra.prefix} with gateway #{extra.gateway}" }
          parts.join(", ")
        end

        private def wait_until_running : Nil
          @reporter.phase("waiting for #{name} to start on #{@target.name}")
          deadline = Time.instant + Move.boot_timeout
          loop do
            info = begin
              @target.domain(name)
            rescue Host::Error
              nil
            end
            if info && (info.state.shut_off? || info.state.crashed?)
              raise Error.new("#{name} stopped while it was starting on #{@target.name}")
            end
            break if info && info.state.running?
            raise Error.new("#{name} didn't start on #{@target.name} within #{Move.boot_timeout.total_minutes.to_i} minutes") if Time.instant >= deadline
            @reporter.check_cancelled!
            sleep Move.poll_interval
          end
          @reporter.log("#{name} is running on #{@target.name}. Hot Dish didn't wait for its guest agent or its new address, since the address has to be set by hand")
        end

        private def shut_down : Nil
          limit = Service.shutdown_timeout
          @reporter.phase("shutting down #{name} on #{@source.name}")
          @source.power(name, HostTypes::PowerAction::Shutdown)
          return if wait_off(limit)
          unless @force_off
            raise Error.new("#{name} didn't shut down within #{limit.total_seconds.to_i} seconds, so it wasn't moved. Shut it down from inside the VM and move it again, or move it again and allow Hot Dish to cut the power")
          end
          @reporter.log("#{name} didn't shut down within #{limit.total_seconds.to_i} seconds, cutting the power as you allowed")
          @source.power(name, HostTypes::PowerAction::ForceOff)
          raise Error.new("#{name} didn't turn off even after cutting the power") unless wait_off(Service.force_off_timeout)
        end

        private def wait_off(limit : Time::Span) : Bool
          deadline = Time.instant + limit
          loop do
            info = @source.domain(name)
            return true if info.nil? || info.state.shut_off?
            return false if Time.instant >= deadline
            @reporter.check_cancelled!
            sleep Move.poll_interval
          end
        end

        private def copy(disk : HostTypes::MoveSource, keys : Credentials, token : String) : Nil
          several = disk.files.size > 1
          @reporter.phase(several ? "copying the disks to #{@target.name}" : "copying the disk to #{@target.name}")
          what = several ? "#{disk.files.size} disk files (#{disk.files.map(&.name).join(", ")})" : Move.human_bytes(disk.total_bytes)
          @reporter.log("copying #{several ? "#{Move.human_bytes(disk.total_bytes)} in #{what}" : what} from #{@source.name} to #{@target.name}, trying #{@links.map { |link| "#{link}:#{Move.port}" }.join(", then ")}")
          receive = HostTypes::MoveReceive.new(name, "disk", token, keys.receiver_keys, Move.port, Move.wait_seconds, disk.total_bytes, disk.files)
          send = HostTypes::MoveSend.new(name, "disk", token, keys.sender_keys, @links, Move.port, disk.disk_path, Move.probe_seconds, Move.connect_seconds, disk.files)
          landed = Channel(HostTypes::MoveTransfer | Exception).new(1)
          spawn(name: "move-receive-#{name}") do
            outcome = begin
              @target.move_receive(receive, @reporter)
            rescue error
              error
            end
            landed.send(outcome)
          end
          sent = begin
            @source.move_send(send, @reporter)
          rescue error : Jobs::Cancelled
            raise error
          rescue error
            other = select
            when value = landed.receive
              value
            when timeout(2.seconds)
              nil
            end
            if other.is_a?(Exception) && !other.is_a?(Jobs::Cancelled) && !other.message.to_s.includes?("didn't connect")
              raise Error.new("#{@target.name} couldn't take the copy: #{other.message}")
            end
            raise Error.new("#{@source.name} couldn't send the disk to #{@target.name}: #{error.message}. #{Move.reach_advice(@source.name, @target.name)}")
          end
          received = select
          when value = landed.receive
            value
          when timeout(Move.receive_grace)
            raise Error.new("#{@target.name} never said whether the copy arrived")
          end
          raise Error.new("#{@target.name} couldn't take the copy: #{received.message}") if received.is_a?(Exception)
          rate = sent.rate
          if disk.files.empty?
            unless received.sha256 == sent.sha256 && received.bytes == sent.bytes && sent.bytes == disk.bytes
              raise Error.new("the copy on #{@target.name} doesn't match the disk on #{@source.name}, so nothing was switched over")
            end
            @reporter.log("copied #{Move.human_bytes(sent.bytes)} in #{sent.seconds.round.to_i}s#{rate > 0 ? " (#{Move.rate_words(rate)})" : ""} through #{sent.address}, sha256 #{sent.sha256} matches on both hosts")
            return
          end
          disk.files.each do |file|
            mine = sent.files.find { |entry| entry.name == file.name }
            theirs = received.files.find { |entry| entry.name == file.name }
            unless mine && theirs && mine.sha256 == theirs.sha256 && mine.bytes == theirs.bytes && mine.bytes == file.bytes
              raise Error.new("the copy of #{file.name} on #{@target.name} doesn't match the one on #{@source.name}, so nothing was switched over")
            end
          end
          @reporter.log("copied #{Move.human_bytes(sent.bytes)} in #{sent.seconds.round.to_i}s#{rate > 0 ? " (#{Move.rate_words(rate)})" : ""} through #{sent.address}")
          sent.files.each { |entry| @reporter.log("#{entry.name}: #{Move.human_bytes(entry.bytes)}, sha256 #{entry.sha256} matches on both hosts") }
        end

        private def apply_firewall : Nil
          desired = Firewalls::Repo.desired(@vm.id)
          return unless desired
          @reporter.phase("applying the firewall on #{@target.name}")
          @target.set_firewall(name, @mac, new_addresses, desired)
          @firewall = desired
          @reporter.log("#{name} allows #{desired.size} inbound #{desired.size == 1 ? "rule" : "rules"} on #{@target.name}, everything else inbound is blocked")
        end

        private def wait_until_up : Nil
          @reporter.phase("waiting for #{name} to start on #{@target.name}")
          deadline = Time.instant + Move.boot_timeout
          until agent_alive?
            info = begin
              @target.domain(name)
            rescue Host::Error
              nil
            end
            if info && (info.state.shut_off? || info.state.crashed?)
              raise Error.new("#{name} stopped while it was starting on #{@target.name}")
            end
            raise Error.new("#{name} started on #{@target.name} but its guest agent didn't answer within #{Move.boot_timeout.total_minutes.to_i} minutes") if Time.instant >= deadline
            @reporter.check_cancelled!
            sleep Move.poll_interval
          end
          @reporter.log("#{name}'s guest agent answered on #{@target.name}")
          @reporter.phase("waiting for #{name} to show #{@address.address}")
          deadline = Time.instant + Move.address_timeout
          until shows_address?
            raise Error.new("#{name} is up on #{@target.name} but didn't show #{@address.address} within #{Move.address_timeout.total_seconds.to_i} seconds") if Time.instant >= deadline
            @reporter.check_cancelled!
            sleep Move.poll_interval
          end
          @reporter.log("#{name} shows #{@address.address}")
        end

        private def agent_alive? : Bool
          @target.agent_ping(name)
        rescue Host::Error
          false
        end

        private def shows_address? : Bool
          wanted = IPv6.normalize_any(@address.address)
          @target.guest_interfaces(name).any? { |interface| interface.addresses.any? { |entry| IPv6.normalize_any(entry.split('/').first) == wanted } }
        rescue Host::Error
          false
        end

        private def switch : Nil
          subject = "vm:#{name}"
          Hotdish.db.transaction do |conn|
            updated = conn.exec(
              "UPDATE vms SET host_id = ?, mac = ?, uuid = COALESCE(?, uuid), updated_at = unixepoch() WHERE id = ? AND host_id = ?",
              @target.id, @mac, @uuid, @vm.id, @source.id
            ).rows_affected
            raise Error.new("#{name} changed while it was moving, so it wasn't switched over") unless updated == 1
            keep = new_entries.map(&.id)
            args = [@vm.id] of DB::Any
            keep.each { |id| args << id }
            conn.exec("UPDATE ips SET state = 'free', vm_id = NULL, is_primary = 0, updated_at = unixepoch() WHERE vm_id = ? AND id NOT IN (#{keep.map { "?" }.join(", ")}) AND state IN ('reserved', 'used')", args: args)
            moved = conn.exec("UPDATE ips SET state = 'used', is_primary = 1, updated_at = unixepoch() WHERE id = ? AND vm_id = ?", @address.id, @vm.id).rows_affected
            raise Error.new("#{@address.address} was taken away from #{name} during the move") unless moved == 1
            new_entries.skip(1).each do |extra|
              kept = conn.exec("UPDATE ips SET state = 'used', is_primary = 0, updated_at = unixepoch() WHERE id = ? AND vm_id = ?", extra.id, @vm.id).rows_affected
              raise Error.new("#{extra.address} was taken away from #{name} during the move") unless kept == 1
            end
            conn.exec(IpPool::DROP_FREE_V6_SQL)
            conn.exec("DELETE FROM private_network_members WHERE vm_id = ?", @vm.id)
            disks = conn.exec("UPDATE vm_disks SET pending_start = 0, updated_at = unixepoch() WHERE vm_id = ?", @vm.id).rows_affected
            unless @files.nil? || disks == @data_drives
              raise Error.new("#{name} has #{disks} extra #{disks == 1 ? "disk" : "disks"} in Hot Dish but #{@data_drives} were copied, so it wasn't switched over")
            end
            {"metrics_1m", "metrics_1h", "bandwidth_daily"}.each do |table|
              conn.exec("UPDATE OR REPLACE #{table} SET host_id = ? WHERE host_id = ? AND subject = ?", @target.id, @source.id, subject)
            end
            conn.exec("UPDATE vm_moves SET state = 'switched' WHERE id = ?", @move_id)
          end
        end

        private def after_switch : Nil
          @firewall.try { |rules| Firewalls::Repo.record_applied(@vm.id, rules) }
          Backups::ChainReset.mark(@vm.id, "moved")
          Limits.reapply(@target, @vm.id, @reporter) unless Limits.for(@vm.id).none?
          Service.reapply_autostart(@target, @vm.id, @reporter)
          @reporter.log("#{name} now runs on #{@target.name} at #{address_words}")
          @reporter.log(manual_settings) if @manual
          Audit.record("vm.moved", @actor, name, details)
          notify(@source.id)
          notify(@target.id)
          Vlans.cleanup_unused(@source.id, @actor)
          @reporter.phase("removing the old copy from #{@source.name}")
          begin
            @source.move_discard(name, true, @files)
            @reporter.log("removed the old copy of #{name} and its #{(@files.try(&.size) || 1) > 1 ? "disk files" : "disk"} from #{@source.name}")
          rescue error : Host::Error
            @reporter.log(Move.leftover_message(name, @source.name, error.message))
          end
          forget_old_address
          Moving.finish(@move_id, "done")
          Repo.publish_state(@vm.id)
          Events.publish("vm:#{name}", "moved", {host_id: @target.id, host: @target.name, address: @address.address, ipv6: @address6.try(&.address)})
        end

        private def notify(host_id : Int64) : Nil
          Move.hosts_changed.call(host_id)
        rescue error
          Log.warn { "couldn't tell host #{host_id} about the move: #{error.message}" }
        end

        private def forget_old_address : Nil
          path = Keys.known_hosts_path
          return unless File.exists?(path)
          @old_addresses.each { |entry| Shell.run("ssh-keygen", ["-R", entry, "-f", path]) }
          File.delete?("#{path}.old")
        rescue error
          Log.warn { "couldn't clean known_hosts after moving #{name}: #{error.message}" }
        end

        private def roll_back(error : Exception) : Nil
          reason = error.is_a?(Jobs::Cancelled) ? "the move was cancelled" : (error.message || error.class.name)
          @reporter.log("the move stopped (#{reason}), putting #{name} back as it was on #{@source.name}")
          cleaned = discard
          Hotdish.db.transaction do |conn|
            conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", @address.id, @vm.id)
            @address6.try { |extra| conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", extra.id, @vm.id) }
            @extras.each { |extra| conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", extra.id, @vm.id) }
            conn.exec(IpPool::DROP_FREE_V6_SQL)
          end
          restart_source(cleaned)
          Moving.finish(@move_id, "failed", reason)
          Repo.publish_state(@vm.id)
          Audit.record("vm.moved", @actor, name, details.merge({"error" => reason}), Audit::Result::Failed)
          Vlans.cleanup_unused(@target.id, @actor) if @address.vlan
        rescue nested
          Log.error(exception: nested) { "rolling back the move of #{name} failed" }
          @reporter.log("couldn't finish putting #{name} back: #{nested.message}")
        end

        private def discard : Bool
          @target.move_discard(name, @placed, @files)
          @reporter.log(@placed ? "removed the new copy of #{name} from #{@target.name}" : "removed the partial copy from #{@target.name}")
          true
        rescue error
          @reporter.log("couldn't clean up on #{@target.name}: #{error.message}")
          false
        end

        private def restart_source(cleaned : Bool) : Nil
          return unless @was_running
          if @started && !cleaned
            @reporter.log("#{name} may still be running on #{@target.name}, so it was left off on #{@source.name} to keep two copies from running. Check #{@target.name}, then start #{name}")
            return
          end
          @source.power(name, HostTypes::PowerAction::Start)
          @reporter.log("started #{name} again on #{@source.name}")
        rescue error
          @reporter.log("couldn't start #{name} again on #{@source.name}: #{error.message}. Start it from its page")
        end
      end
    end
  end
end
