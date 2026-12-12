require "../vms/guest_network"
require "../vms/vm"
require "../vms/ip_pool"
require "./errors"
require "./rules"
require "./repo"

module Hotdish
  module Firewalls
    enum Status
      Off
      Applied
      Pending
      Failed
    end

    module Service
      @@host_locks = {} of Int64 => Mutex
      @@mutex = Mutex.new

      def self.create(name : String, inputs : Array(RuleInput), actor : Audit::Actor) : Firewall
        clean = validate_name(name)
        rules = Rules.parse_all(inputs)
        ensure_unique(clean, nil)
        id = begin
          Hotdish.db.transaction do |conn|
            new_id = Repo.insert(conn, clean)
            Repo.replace_rules(conn, new_id, rules)
            new_id
          end
        rescue error : SQLite3::Exception
          raise ValidationError.new("a firewall named #{clean} already exists") if VMs.unique_violation?(error)
          raise error
        end
        Audit.record("firewall.create", actor, clean, {"id" => id.to_s, "rules" => rules.size.to_s})
        Repo.find!(id)
      end

      def self.update(id : Int64, name : String, inputs : Array(RuleInput), actor : Audit::Actor) : {Firewall, Array(Int64)}
        existing = Repo.find!(id)
        clean = validate_name(name)
        rules = Rules.parse_all(inputs)
        ensure_unique(clean, id)
        begin
          Hotdish.db.transaction do |conn|
            conn.exec("UPDATE firewalls SET name = ?, updated_at = unixepoch() WHERE id = ?", clean, id)
            Repo.replace_rules(conn, id, rules)
          end
        rescue error : SQLite3::Exception
          raise ValidationError.new("a firewall named #{clean} already exists") if VMs.unique_violation?(error)
          raise error
        end
        details = {"id" => id.to_s, "rules" => rules.size.to_s}
        details["previous_name"] = existing.name if existing.name != clean
        Audit.record("firewall.update", actor, clean, details)
        {Repo.find!(id), reapply(Repo.vms(id), actor, clean, Jobs::Subject.firewall(id, clean))}
      end

      def self.delete(id : Int64, actor : Audit::Actor) : Nil
        existing = Repo.find!(id)
        users = Repo.vms(id)
        unless users.empty?
          raise InUseError.new("#{existing.name} is still assigned to #{users.map(&.name).join(", ")}. Remove it from #{users.size == 1 ? "that VM" : "those VMs"} first")
        end
        Hotdish.db.writer.exec("DELETE FROM firewalls WHERE id = ?", id)
        Audit.record("firewall.delete", actor, existing.name, {"id" => id.to_s})
      end

      def self.resolve(ids : Array(Int64)) : Array(Firewall)
        ids.uniq.map { |id| Repo.find?(id) || raise ValidationError.new("firewall #{id} doesn't exist") }
      end

      def self.assign(vm : VMs::VM, firewall_ids : Array(Int64), actor : Audit::Actor) : Int64
        current = VMs::Repo.find?(vm.id) || raise VMs::NotFoundError.new("#{vm.name} no longer exists")
        chosen = resolve(firewall_ids)
        raise Error.new("#{current.name} isn't ready yet. Wait for it to finish setting up") unless current.ready?
        raise Error.new(VMs::GuestNetwork.refusal(current.name, "put a firewall on it")) unless chosen.empty? || VMs::GuestNetwork.managed?(current.id)
        Hotdish.db.transaction { |conn| Repo.assign(conn, current.id, chosen.map(&.id)) }
        Audit.record("vm.firewall", actor, current.name, {"firewalls" => chosen.map(&.name).join(", ")})
        enqueue(current.host_id, [current.id], actor, "vm.firewall", current.id, force: true, subject: Jobs::Subject.vm(current.id, current.name))
      end

      def self.reapply(vms : Array(VMs::VM), actor : Audit::Actor, reason : String, subject : Jobs::Subject? = nil) : Array(Int64)
        vms.group_by(&.host_id).map do |host_id, group|
          enqueue(host_id, group.map(&.id), actor, "firewall.apply", nil, reason, subject: subject)
        end
      end

      def self.retry(vm : VMs::VM, actor : Audit::Actor) : Int64
        raise Error.new("#{vm.name} isn't ready yet. Wait for it to finish setting up") unless vm.ready?
        Audit.record("vm.firewall.retry", actor, vm.name)
        enqueue(vm.host_id, [vm.id], actor, "vm.firewall", vm.id, force: true, subject: Jobs::Subject.vm(vm.id, vm.name))
      end

      def self.status(vm_id : Int64) : {Status, String?}
        desired = Repo.desired(vm_id)
        state = Repo.state(vm_id)
        if error = state.try(&.error)
          return {Status::Failed, error}
        end
        if desired.nil?
          return {Status::Off, nil} if state.nil? || state.applied.nil?
          return {Status::Pending, nil}
        end
        state.try(&.applied) == desired.to_json ? {Status::Applied, nil} : {Status::Pending, nil}
      end

      def self.apply(vm : VMs::VM, reporter : Jobs::Reporter, force : Bool = false) : Bool
        current = VMs::Repo.find?(vm.id)
        unless current
          reporter.log("#{vm.name} no longer exists, skipping it")
          return true
        end
        desired = Repo.desired(current.id)
        if reason = nothing_to_do(current, desired, force)
          reporter.log(reason)
          return true
        end
        host, addresses = target(current)
        push(host, current, addresses, desired, reporter)
      rescue error : Error
        reporter.log(error.message.to_s)
        Repo.record_error(vm.id, error.message.to_s)
        false
      end

      private def self.nothing_to_do(vm : VMs::VM, desired : Array(HostTypes::FirewallRule)?, force : Bool) : String?
        state = Repo.state(vm.id)
        if desired.nil? && (state.nil? || state.applied.nil?)
          Repo.clear_state(vm.id) if state
          return "#{vm.name} has no firewall, nothing to change"
        end
        return if force || state.nil? || state.error
        "#{vm.name} already has these rules" if state.applied == desired.to_json
      end

      private def self.target(vm : VMs::VM) : {Host, Array(String)}
        raise Error.new("#{vm.name} isn't ready, so its firewall wasn't changed") unless vm.ready?
        host = Hosts.get?(vm.host_id) || raise Error.new("the host for #{vm.name} isn't connected")
        addresses = VMs::IpPool.addresses_for(vm.id).map(&.address)
        raise Error.new("#{vm.name} has no address, so there's nothing to apply its firewall to") if addresses.empty?
        {host, addresses}
      end

      private def self.push(host : Host, vm : VMs::VM, addresses : Array(String), desired : Array(HostTypes::FirewallRule)?, reporter : Jobs::Reporter) : Bool
        lock_for(vm.host_id).synchronize { host.set_firewall(vm.name, vm.mac, addresses, desired) }
        Repo.record_applied(vm.id, desired)
        if desired
          reporter.log("applied #{desired.size} inbound #{desired.size == 1 ? "rule" : "rules"} to #{vm.name}, everything else inbound is blocked")
        else
          reporter.log("removed the firewall from #{vm.name}")
        end
        true
      rescue error : Host::Error
        message = error.message || "the host didn't say why"
        reporter.log("couldn't update the firewall on #{vm.name}: #{message}")
        Repo.record_error(vm.id, message)
        false
      end

      def self.after_create(vm_id : Int64, reporter : Jobs::Reporter) : Nil
        vm = VMs::Repo.find?(vm_id)
        return unless vm
        return if Repo.desired(vm.id).nil?
        reporter.phase("checking the firewall")
        apply(vm, reporter, force: true)
      rescue error
        reporter.log("couldn't check the firewall: #{error.message}")
      end

      def self.resume(job : Jobs::Job) : Nil
        ids = job.vm_id.try { |id| [id] } || job_vm_ids(job)
        return if ids.empty?
        vms = ids.compact_map { |id| VMs::Repo.find?(id) }
        return if vms.empty?
        reapply(vms, job.audit_actor, "after a restart", job.subject_type == Jobs::Subject::FIREWALL ? job.subject : nil)
      end

      private def self.job_vm_ids(job : Jobs::Job) : Array(Int64)
        raw = JSON.parse(job.params).as_h?.try(&.["vm_ids"]?).try(&.as_s?) || ""
        raw.split(',').compact_map(&.strip.to_i64?)
      rescue JSON::ParseException
        [] of Int64
      end

      private def self.enqueue(host_id : Int64, vm_ids : Array(Int64), actor : Audit::Actor, kind : String, vm_id : Int64?, reason : String? = nil, force : Bool = false, subject : Jobs::Subject? = nil) : Int64
        params = {"vm_ids" => vm_ids.join(",")}
        params["firewall"] = reason if reason
        Jobs.enqueue(kind, host_id: host_id, actor: actor, vm_id: vm_id, params: params, subject: subject) do |reporter|
          failed = [] of String
          vm_ids.each do |id|
            reporter.check_cancelled!
            vm = VMs::Repo.find?(id)
            next reporter.log("vm #{id} no longer exists, skipping it") unless vm
            reporter.phase("updating the firewall on #{vm.name}")
            failed << vm.name unless apply(vm, reporter, force)
          end
          raise Error.new("couldn't update the firewall on #{failed.join(", ")}") unless failed.empty?
        end
      end

      private def self.lock_for(host_id : Int64) : Mutex
        @@mutex.synchronize { @@host_locks[host_id] ||= Mutex.new(:reentrant) }
      end

      private def self.validate_name(name : String) : String
        clean = name.strip
        raise ValidationError.new("give the firewall a name") if clean.empty?
        raise ValidationError.new("firewall names are limited to #{MAX_NAME} characters") if clean.size > MAX_NAME
        clean
      end

      private def self.ensure_unique(name : String, except_id : Int64?) : Nil
        taken = Repo.find_by_name?(name)
        raise ValidationError.new("a firewall named #{name} already exists") if taken && taken.id != except_id
      end
    end
  end
end
