module Hotdish
  module Remote
    module Join
      class Cancel
        def initialize(@id : Int64, @actor : Audit::Actor)
        end

        def call : Row?
          id = @id
          row = Repository.new.find(id) || return nil
          Hotdish.db.transaction do |conn|
            conn.exec("DELETE FROM enrollment_tokens WHERE token_hash = ? AND used_at IS NULL", row.token_hash)
            conn.exec("DELETE FROM host_joins WHERE id = ?", id)
          end
          Audit.record("host.join_cancel", @actor, target: "join:#{id}", details: {"name" => row.name || ""})
          Progress.new.announce(id)
          row
        end
      end
    end
  end
end
