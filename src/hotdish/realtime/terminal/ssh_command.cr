module Hotdish
  module Realtime
    module Terminal
      class SshCommand
        def call(target : Target, identity : String, known_hosts : String) : Array(String)
          ip = target.tailscale_ip
          raise Error.new("this VM has no Tailscale address") unless ip
          raise Error.new("that isn't a valid SSH username") unless SSH_USERNAME.matches?(target.username)
          raise Error.new("the Tailscale address for this VM isn't valid") unless ::Socket::IPAddress.valid?(ip)
          [
            "ssh", "-tt",
            "-F", "/dev/null",
            "-i", identity,
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "UserKnownHostsFile=#{known_hosts}",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=15",
            "-o", "IdentitiesOnly=yes",
            "-o", "BatchMode=yes",
            "-o", "HostKeyAlias=hotdish-#{(target.uuid || target.vm_name).gsub(/[^A-Za-z0-9._-]/, "_")}",
            "#{target.username}@#{ip}",
          ]
        end
      end
    end
  end
end
