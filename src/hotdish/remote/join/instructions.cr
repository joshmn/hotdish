module Hotdish
  module Remote
    module Join
      class Instructions
        def web_base(host_header : String?, https : Bool, public : Bool) : String?
          header = host_header.try(&.strip) || return nil
          return nil unless header.matches?(HOST_HEADER)
          host, _, port = header.partition(':')
          return nil if host.downcase == "localhost" || Socket::IPAddress.valid?(host) || !host.includes?('.')
          tailnet = host.downcase.ends_with?(".ts.net")
          return nil if tailnet && public
          return nil unless https || (tailnet && port.empty?)
          "https://#{header.downcase}"
        end

        def command(base : String, token : String, trusted : Bool) : String
          flags = trusted ? "-fsSL" : "-fsSLk"
          "curl #{flags} #{base}/join/#{token} | sudo bash"
        end

        def note(trusted : Bool) : String?
          return nil if trusted
          "-k skips the certificate check, which is fine over Tailscale. On the public internet, open the panel at an https address and make the command from there instead."
        end

        def binary_sha(arch : String) : String
          Artifacts.binary_sha(arch)
        rescue error : Artifacts::Unavailable
          raise Error.new(other_arch_message(arch, error.message))
        end

        def other_arch_message(arch : String, reason : String?) : String
          "This host is #{arch} and this panel is #{Artifacts.panel_arch}. #{reason}. Install Hot Dish on this host yourself instead: on the panel's Hosts page, under Install it yourself instead, make a token, then follow Adding a host, The manual route, in the docs"
        end
      end
    end
  end
end
