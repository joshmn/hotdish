module Hotdish
  module VMs
    module Move
      class Recovery
        def install_waiting : Nil
          Jobs::Slots.register("vm.move") do |job|
            params = Hash(String, String).from_json(job.params)
            vm_id = job.vm_id || raise Error.new("job #{job.id} has no VM")
            address_id = params["address_id"]?.try(&.to_i64?) || raise Error.new("job #{job.id} has no address")
            ipv6_id = params["ipv6_id"]?.try(&.to_i64?)
            extra_ids = params["extra_ids"]?.to_s.split(",").compact_map(&.to_i64?)
            links = params["links"]?.to_s.split(",").reject(&.empty?)
            force_off = params["force_off"]? == "true"
            actor = job.audit_actor
            vm = Repo.find?(vm_id) || raise Error.new("the VM was deleted before its move started")
            Locks.claim(vm.host_id, vm.name)
            ->(reporter : Jobs::DatabaseReporter) do
              begin
                resume_waiting(job, vm_id, address_id, ipv6_id, links, force_off, actor, reporter, extra_ids)
              ensure
                Locks.release(vm.host_id, vm.name)
              end
            end
          end
        end

        def resume_waiting(job : Jobs::Job, vm_id : Int64, address_id : Int64, ipv6_id : Int64?, links : Array(String), force_off : Bool, actor : Audit::Actor, reporter : Jobs::DatabaseReporter, extra_ids : Array(Int64) = [] of Int64) : Nil
          vm = Repo.find?(vm_id) || raise Error.new("the VM was deleted before its move started")
          move = Moving.for_job(job.id)
          source = Hosts.get?(vm.host_id)
          target = move.try { |row| Hosts.get?(row.target_host_id) }
          address = IpPool.find_by_id?(address_id)
          extras = extra_ids.compact_map { |id| IpPool.find_by_id?(id) }.select { |entry| entry.vm_id == vm_id }
          unless move && move.state == "running" && source && target && address && extras.size == extra_ids.size
            settle_interrupted(vm, job, reporter)
            raise Error.new("couldn't pick the move back up after the panel restarted. Start it again")
          end
          Runner.new(move.id, vm, source, target, address, links, force_off, actor, reporter, ipv6_id.try { |id| IpPool.find_by_id?(id) }, extras).run
        end

        def settle_interrupted(vm : VM, job : Jobs::Job, reporter : Jobs::Reporter) : Bool
          move = Moving.for_job(job.id) || Moving.active(vm.id)
          return false unless move && move.state.in?("running", "switched")
          current = Repo.find?(vm.id) || return false
          if move.switched? || current.host_id == move.target_host_id
            reporter.log("#{current.name} had already switched to #{Destinations.new.host_name(move.target_host_id) || "its new host"} when the panel restarted")
            Finish.resume(current, move, job, reporter)
            return true
          end
          target = Hosts.get?(move.target_host_id)
          cleaned = false
          if target && Destinations.new.online?(target)
            begin
              names = Hosts.get?(current.host_id).try { |source| Destinations.new.online?(source) ? file_names(source, current.name) : nil }
              target.move_discard(move.vm_name, true, names)
              cleaned = true
              reporter.log("removed the half-made copy of #{move.vm_name} from #{target.name}")
            rescue error : Host::Error
              reporter.log("couldn't remove the half-made copy from #{target.name}: #{error.message}")
            end
          end
          Hotdish.db.transaction do |conn|
            move.address_id.try { |id| conn.exec("#{IpPool::RELEASE_ADDRESS_SQL} AND vm_id = ?", id, current.id) }
            IpPool.release_ipv6_reserved_on(conn, move.target_host_id, current.id)
            IpPool.release_reserved_on(conn, move.target_host_id, current.id)
            conn.exec(IpPool::DROP_FREE_V6_SQL)
          end
          if move.was_running
            source = Hosts.get?(current.host_id)
            if move.started_on_target && !cleaned
              reporter.log("#{current.name} may still be running on #{target.try(&.name) || "the new host"}, so it was left off on its old host. Check the new host, then start #{current.name}")
            elsif source && Destinations.new.online?(source)
              begin
                source.power(current.name, HostTypes::PowerAction::Start)
                reporter.log("started #{current.name} again on #{source.name}")
              rescue error : Host::Error
                reporter.log("couldn't start #{current.name} again: #{error.message}")
              end
            else
              reporter.log("#{current.name}'s old host is offline. Start #{current.name} once it's back")
            end
          end
          Moving.finish(move.id, "failed", "the panel restarted during the move")
          Repo.publish_state(current.id)
          Audit.record("vm.moved", Audit::Actor.system, current.name, {"error" => "the panel restarted during the move", "job_id" => job.id.to_s}, Audit::Result::Failed)
          false
        end

        def settle_leftovers(host_id : Int64? = nil) : Nil
          Moving.leftovers.each do |move|
            next if host_id && host_id != move.source_host_id && host_id != move.target_host_id
            next unless Hosts.get?(move.source_host_id) && Hosts.get?(move.target_host_id)
            job = move.job_id.try { |id| Jobs.find(id) } || next
            vm = Repo.find?(move.vm_id) || next
            settle_interrupted(vm, job, Jobs::DatabaseReporter.new(job.id))
          rescue error
            Log.error(exception: error) { "couldn't settle the unfinished move of #{move.vm_name}" }
          end
        end

        def file_names(host : Host, name : String) : Array(String)?
          source = host.move_source(name)
          source.files.empty? ? nil : source.files.map(&.name)
        rescue Host::Error
          nil
        end
      end
    end
  end
end
