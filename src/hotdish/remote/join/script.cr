module Hotdish
  module Remote
    module Join
      module Script
        TEMPLATE     = {{ read_file("#{__DIR__}/join.sh") }}
        SHA_FORMAT   = /\A[0-9a-f]{64}\z/
        ALLOWED_FLAG = Set{"--no-tailscale-ssh", "--no-auto-updates", "--no-time-sync", "--no-libvirt-guests"}

        record Settings,
          base : String,
          token : String,
          insecure : Bool,
          agent_url : String,
          panel_arch : String,
          binary_sha : String,
          deploy_sha : String,
          tailscale : Bool,
          create_bridge : Bool,
          flags : Array(String)

        def self.settings(row : Row, token : String) : Settings
          arch = Artifacts.panel_arch
          Settings.new(row.base_url, token, !row.trusted, row.agent_url, arch, Artifacts.binary_sha(arch), Artifacts.deploy_sha, row.tailscale, row.create_bridge, Installer.choice_flags)
        end

        def self.render(settings : Settings) : String
          raise Error.new("the panel address doesn't look right") unless settings.base.matches?(URL_FORMAT) && settings.agent_url.matches?(URL_FORMAT)
          raise Error.new("that token isn't valid") unless settings.token.matches?(TOKEN_FORMAT)
          raise Error.new("unknown architecture") unless Artifacts::ARCHES.includes?(settings.panel_arch)
          raise Error.new("the checksums aren't valid sha256 hashes") unless settings.binary_sha.matches?(SHA_FORMAT) && settings.deploy_sha.matches?(SHA_FORMAT)
          flags = settings.flags.select { |flag| ALLOWED_FLAG.includes?(flag) }
          lines = [
            "HD_BASE=#{q(settings.base)}",
            "HD_TOKEN=#{q(settings.token)}",
            "HD_ENROLL_TOKEN=#{q(Join.full_token(settings.token))}",
            "HD_INSECURE=#{settings.insecure ? 1 : 0}",
            "HD_AGENT_URL=#{q(settings.agent_url)}",
            "HD_PANEL_ARCH=#{q(settings.panel_arch)}",
            "HD_BINARY_SHA=#{q(settings.binary_sha)}",
            "HD_DEPLOY_SHA=#{q(settings.deploy_sha)}",
            "HD_TAILSCALE=#{settings.tailscale ? 1 : 0}",
            "HD_CREATE_BRIDGE=#{settings.create_bridge ? 1 : 0}",
            "HD_FLAGS=(#{flags.map { |flag| q(flag) }.join(" ")})",
          ]
          TEMPLATE.sub("@@SETTINGS@@", lines.join("\n"))
        end

        private def self.q(text : String) : String
          Process.quote_posix(text)
        end
      end
    end
  end
end
