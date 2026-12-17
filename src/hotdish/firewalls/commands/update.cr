module Hotdish
  module Firewalls
    module Commands
      class Update
        def initialize(@id : Int64, @name : String, @inputs : Array(RuleInput), @actor : Audit::Actor)
        end

        def call : {Firewall, Array(Int64)}
          name = @name
          id = @id
          existing = Repo.find!(id)
          clean = FirewallName.new.validate_name(name)
          rules = Rules.parse_all(@inputs)
          FirewallName.new.ensure_unique(clean, id)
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
          Audit.record("firewall.update", @actor, clean, details)
          {Repo.find!(id), ApplyJobs.new.reapply(Repo.vms(id), @actor, clean, Jobs::Subject.firewall(id, clean))}
        end
      end
    end
  end
end
