module Hotdish
  module Firewalls
    module Commands
      class Delete
        def initialize(@id : Int64, @actor : Audit::Actor)
        end

        def call : Nil
          id = @id
          existing = Repo.find!(id)
          users = Repo.vms(id)
          unless users.empty?
            raise InUseError.new("#{existing.name} is still assigned to #{users.map(&.name).join(", ")}. Remove it from #{users.size == 1 ? "that VM" : "those VMs"} first")
          end
          Hotdish.db.writer.exec("DELETE FROM firewalls WHERE id = ?", id)
          Audit.record("firewall.delete", @actor, existing.name, {"id" => id.to_s})
        end
      end
    end
  end
end
