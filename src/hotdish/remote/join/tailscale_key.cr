module Hotdish
  module Remote
    module Join
      class TailscaleKey
        def tailscale_key(row : Row, ip : String?) : String
          raise Error.new("this command hasn't started yet") unless row.running?
          name = row.name || raise Error.new("this command hasn't started yet")
          public = Remote.public?
          key = begin
            Tailscale.auth_key_for(name)
          rescue error : Tailscale::Error
            raise Error.new("the host isn't on Tailscale and the panel couldn't make a key for it: #{error.message}. #{public ? "Fix Tailscale under Settings, Integrations, or log this host in to Tailscale yourself, or make a new command with Don't use Tailscale" : "Log this host in to Tailscale yourself and run the command again"}")
          end
          unless key
            raise Error.new("the host isn't on Tailscale and the panel can't make a key for it. #{public ? "Set up Tailscale under Settings, Integrations, or log this host in to Tailscale yourself, or make a new command with Don't use Tailscale" : "Log this host in to Tailscale yourself and run the command again"}")
          end
          Audit.record("host.join_tailscale_key", Audit::Actor.new("join", source_ip: ip), target: "join:#{row.id}", details: {"name" => name})
          key
        end
      end
    end
  end
end
