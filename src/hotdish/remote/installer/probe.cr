require "./request"
require "./network"

module Hotdish
  module Remote
    class Installer
      record Probe,
        os_id : String,
        os_version : String,
        arch : String,
        hostname : String,
        uid : Int32,
        kvm : Bool,
        sudo : String,
        bridges : Array(String),
        tailscale_ip : String?,
        installed : Bool do
        SCRIPT = <<-'SH'
          [ -r /etc/os-release ] && . /etc/os-release
          echo "os_id=${ID:-unknown}"
          echo "os_version=${VERSION_ID:-unknown}"
          echo "arch=$(uname -m)"
          echo "hostname=$(hostname -s 2>/dev/null || hostname)"
          echo "uid=$(id -u)"
          if [ -e /dev/kvm ]; then echo "kvm=yes"; else echo "kvm=no"; fi
          if [ "$(id -u)" = 0 ]; then echo "sudo=root"; elif sudo -n true >/dev/null 2>&1; then echo "sudo=yes"; else echo "sudo=no"; fi
          for d in /sys/class/net/*; do [ -d "$d/bridge" ] && echo "bridge=${d##*/}"; done
          echo "tailscale_ip=$(ip -4 -o addr show dev tailscale0 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
          if [ -x /usr/local/bin/hotdish ]; then echo "installed=yes"; fi
          exit 0
          SH

        def self.command : String
          "sh -c #{Process.quote_posix(SCRIPT)}"
        end

        IGNORED_BRIDGES = /\A(virbr|docker|br-[0-9a-f]{12}|lxcbr|podman|cni|flannel|cali)/

        def self.parse(output : String) : Probe
          values = {} of String => String
          bridges = [] of String
          output.each_line do |line|
            key, equals, value = line.strip.partition('=')
            next if equals.empty?
            if key == "bridge"
              bridges << value unless value.empty?
            else
              values[key] = value
            end
          end
          new(
            values["os_id"]? || "unknown",
            values["os_version"]? || "unknown",
            values["arch"]? || "unknown",
            values["hostname"]? || "",
            values["uid"]?.try(&.to_i?) || -1,
            values["kvm"]? == "yes",
            values["sudo"]? || "no",
            bridges,
            values["tailscale_ip"]?.try(&.presence),
            values["installed"]? == "yes"
          )
        end

        def self.normalize_arch(arch : String) : String
          case arch
          when "x86_64", "amd64"
            "amd64"
          when "aarch64", "arm64"
            "arm64"
          else
            arch
          end
        end

        def self.panel_arch : String
          {% if flag?(:aarch64) %}
            "arm64"
          {% else %}
            "amd64"
          {% end %}
        end

        def normalized_arch : String
          Probe.normalize_arch(arch)
        end

        def usable_bridges : Array(String)
          bridges.reject(&.matches?(IGNORED_BRIDGES))
        end

        def ubuntu_ok? : Bool
          return false unless os_id == "ubuntu"
          parts = os_version.split('.').map { |part| part.to_i? || 0 }
          major = parts[0]? || 0
          minor = parts[1]? || 0
          major > 24 || (major == 24 && minor >= 4)
        end

        def suggested_name : String
          cleaned = hostname.downcase.gsub(/[^a-z0-9._-]/, "-").lstrip("._-")
          cleaned = cleaned[0, 63]
          cleaned.empty? ? "host" : cleaned
        end

        def problems(request : Request, panel_arch : String = Probe.panel_arch) : Array(String)
          list = [] of String
          list << "this server runs #{os_id == "unknown" ? "an unknown system" : "#{os_id} #{os_version}"}. Hot Dish needs Ubuntu 24.04 or newer" unless ubuntu_ok?
          list << "this server has no /dev/kvm, so it can't run fast virtual machines. turn on virtualization (VT-x or AMD-V) in its BIOS, or this server can't be used" unless kvm
          if sudo == "no"
            list << "#{request.username} can't run sudo without a password on this server. log in as root, or on the server run: echo '#{request.username} ALL=(ALL) NOPASSWD:ALL' | sudo tee /etc/sudoers.d/hotdish-install"
          end
          unless normalized_arch == panel_arch
            list << "this server is #{normalized_arch} but this panel is #{panel_arch}, and the panel can only send its own build. install it yourself with the command below instead"
          end
          wanted = request.bridge
          if usable_bridges.empty?
            if !request.create_bridge
              list << "this server has no network bridge yet. tick the box to have Hot Dish create one, or create one (br0) yourself and try again"
            elsif wanted && wanted != Network::BRIDGE_NAME
              list << "this server has no bridge called #{wanted}. leave the bridge blank and Hot Dish will create #{Network::BRIDGE_NAME}"
            end
          elsif wanted && !usable_bridges.includes?(wanted)
            list << "this server has no bridge called #{wanted}. it has: #{usable_bridges.join(", ")}"
          end
          list
        end

        def chosen_bridge(request : Request) : String
          request.bridge || usable_bridges.first? || Network::BRIDGE_NAME
        end

        def summary : String
          "#{os_id} #{os_version}, #{normalized_arch}, kvm #{kvm ? "yes" : "no"}, bridges #{usable_bridges.empty? ? "none" : usable_bridges.join(" ")}, tailscale #{tailscale_ip || "not set up"}"
        end
      end
    end
  end
end
