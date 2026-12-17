module Hotdish
  module Firewalls
    module Commands
      class Create
        def initialize(@name : String, @inputs : Array(RuleInput), @actor : Audit::Actor)
        end

        def call : Firewall
          clean = FirewallName.new.validate_name(@name)
          rules = Rules.parse_all(@inputs)
          FirewallName.new.ensure_unique(clean, nil)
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
          Audit.record("firewall.create", @actor, clean, {"id" => id.to_s, "rules" => rules.size.to_s})
          Repo.find!(id)
        end
      end
    end
  end
end
