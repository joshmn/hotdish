module Hotdish
  module VMs
    module Commands
      class BringIn
        def initialize(@host_id : Int64, @picks : Array(Service::ImportPick), @actor : Audit::Actor, @restart_at : Time? = nil, @now : Time = Time.utc)
        end

        def call : Int64
          restart_at = @restart_at
          raise ValidationError.new("pick at least one VM to bring in") if @picks.empty?
          if at = restart_at
            raise ValidationError.new("pick a restart time in the future") if at <= @now
            raise ValidationError.new("pick a restart time within the next #{Restarts::MAX_AHEAD.days} days") if at > @now + Restarts::MAX_AHEAD
          end
          host = Hosts.get?(@host_id) || raise ValidationError.new("host #{@host_id} isn't connected")
          survey = Import.survey(host.id)
          chosen = @picks.map do |pick|
            candidate = survey.candidates.find { |found| found.name == pick.name } || raise ValidationError.new("#{host.name} has no VM named #{pick.name} that Hot Dish could bring in")
            raise ValidationError.new("#{pick.name} can't come in yet: #{candidate.blockers.first}") unless candidate.ready?
            {candidate, pick.username.strip}
          end
          added = Import.add_pools(host.id, Import.pools(host.id, survey.candidates, chosen.map(&.[0].name)), @actor)
          rows = [] of {Import::Candidate, Int64}
          begin
            chosen.each { |candidate, username| rows << {candidate, ImportInventory.new.insert_import(host, candidate, username)} }
            names = rows.map(&.[0].name)
            names.each { |name| Locks.claim(host.id, name) }
            begin
              params = {"vms" => names.join(", ")}
              restart_at.try { |at| params["restart_at"] = at.to_unix.to_s }
              params["pools"] = added.join(",") unless added.empty?
              Jobs.enqueue("vm.import", host_id: host.id, actor: @actor, params: params, subject: Jobs::Subject.host(host.id, host.name)) do |reporter|
                begin
                  ImportJob.new.run_imports(host, rows, @actor, restart_at, reporter)
                ensure
                  Recovery::ResumeImport.new.drop_import_pools(added, @actor, reporter)
                end
              ensure
                names.each { |name| Locks.release(host.id, name) }
              end
            rescue error
              names.each { |name| Locks.release(host.id, name) }
              raise error
            end
          rescue error
            rows.each { |entry| CreateReservation.new.abort_create(entry[1]) }
            Import.drop_unused_pools(added, @actor)
            Audit.record("vm.import", @actor, host.name, {"vms" => @picks.map(&.name).join(", "), "error" => error.message.to_s}, Audit::Result::Failed)
            raise error
          end
        end
      end
    end
  end
end
