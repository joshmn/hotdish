require "json"
require "../host/types"
require "./choices"

module Hotdish
  module HostHardening
    module Checklist
      enum Group
        Harden
        You
        Info
        Fine
        Off
      end

      OFF_TITLES = {
        "ssh_key_only"        => "SSH still takes passwords",
        "ssh_tailscale_only"  => "SSH answers on every address",
        "firewall"            => "No Hot Dish firewall",
        "sysctl"              => "Kernel network settings are left alone",
        "unattended_upgrades" => "Security updates are left alone",
        "chrony"              => "Clock sync is left alone",
        "journald"            => "Log settings are left alone",
        "libvirt_guests"      => "VM shutdown on reboot is left alone",
      }

      REVERT_TITLES = {
        "ssh_key_only"        => "Let SSH take passwords again",
        "ssh_tailscale_only"  => "Let SSH answer on every address again",
        "firewall"            => "Remove the Hot Dish firewall",
        "sysctl"              => "Put the kernel network settings back",
        "unattended_upgrades" => "Put security updates back how they were",
        "chrony"              => "Put clock sync back how it was",
        "journald"            => "Put the log settings back",
        "libvirt_guests"      => "Put VM shutdown on reboot back how it was",
      }

      OFF_WHY    = "You turned this off in the hardening choices, so Hot Dish leaves it alone."
      REVERT_WHY = "You turned this off in the hardening choices. Harden puts it back the way it was before hardening."

      record Copy, title : String, why : String, todo : String? = nil, bad_title : String? = nil

      record Item, key : String, title : String, why : String, todo : String?, detail : String, ok : Bool, group : Group

      DEFAULT_FIX = {
        "ssh_key_only"        => "harden",
        "ssh_tailscale_only"  => "harden",
        "ssh_allowlist"       => "harden",
        "ssh_closed"          => "harden",
        "tailscale"           => "info",
        "firewall"            => "harden",
        "bridge_nf"           => "harden",
        "sysctl"              => "harden",
        "unattended_upgrades" => "harden",
        "chrony"              => "harden",
        "journald"            => "harden",
        "libvirt_guests"      => "harden",
        "storage"             => "info",
        "accounts"            => "info",
      }

      COPY = {
        "ssh_key_only" => Copy.new(
          "SSH only takes keys",
          "Password and keyboard-interactive logins are off, and root needs a key. Bots try SSH passwords on every public host all day, and a key can't be guessed. Harden sets this in /etc/ssh/sshd_config.d/10-hotdish.conf."),
        "ssh_tailscale_only" => Copy.new(
          "SSH only answers on your tailnet",
          "sshd listens on this host's Tailscale address only. Nobody on the internet can reach the login prompt, only devices on your tailnet."),
        "ssh_allowlist" => Copy.new(
          "SSH only answers the addresses you picked",
          "The firewall lets only your listed addresses reach SSH. Everyone else can't reach the login prompt."),
        "ssh_closed" => Copy.new(
          "SSH is closed",
          "sshd listens on 127.0.0.1 only, so nobody can log in over SSH from the network. The panel's Terminal still works because it goes through the agent. If the agent stops, you'll need your provider's console."),
        "tailscale" => Copy.new(
          "On your tailnet",
          "This host is on Tailscale, so your own devices can reach it without opening anything to the internet."),
        "tailscale:missing" => Copy.new(
          "Not on Tailscale",
          "SSH can't be limited to your tailnet on this host. Unless you pick something else in the hardening choices below, it answers on every address and only takes keys."),
        "firewall" => Copy.new(
          "A firewall keeps the internet out",
          "An nftables table named hotdish drops everything coming in to this host except Tailscale, replies to the host's own connections, ping, DHCP and anything you allowed. VM traffic passes through the host and isn't filtered by it."),
        "bridge_nf" => Copy.new(
          "VM firewalls match what you picked",
          "Bridge filtering (net.bridge.bridge-nf-call-iptables) is only on when you turn VM firewalls on below. It sends every VM's traffic through the host firewall, so Harden never turns it on by itself.",
          nil,
          "Bridge filtering doesn't match what you picked"),
        "bridge_nf:manual" => Copy.new(
          "VMs can lose their network",
          "VM firewalls are on, and something else on this host (usually Docker) drops traffic passing through it, so VMs can lose their network.",
          "Remove Docker from this host if you don't need it. If you do, turn VM firewalls off here: delete /etc/sysctl.d/91-hotdish-vm-firewall.conf, then reboot the host."),
        "bridge_nf:info" => Copy.new(
          "VM firewalls are off on this host",
          "VM traffic doesn't go through the host firewall, so firewall rules you give VMs under Network don't apply. Turn VM firewalls on below if you need them."),
        "sysctl" => Copy.new(
          "Kernel settings are hardened",
          "Turns off ICMP redirects, turns on reverse-path filtering, turns off IP forwarding unless Tailscale routes, Docker or a NAT libvirt network need it, and hides kernel pointers and dmesg from non-root users. Harden writes them to /etc/sysctl.d/90-hotdish.conf."),
        "unattended_upgrades" => Copy.new(
          "Security updates install themselves",
          "Most break-ins use holes that already have a fix. Harden sets up unattended-upgrades to apply security updates daily. It never reboots the host by itself, so kernel updates wait for your next reboot."),
        "unattended_upgrades:manual" => Copy.new(
          "Security updates install themselves",
          "Most break-ins use holes that already have a fix.",
          "This host doesn't use apt, so Harden can't set this up. Turn on automatic security updates with the host's own package manager."),
        "chrony" => Copy.new(
          "The clock stays correct",
          "Logs, certificates and backups all depend on the right time. If nothing is keeping the clock in sync, Harden turns on chrony or systemd-timesyncd, and installs chrony on apt hosts that have neither."),
        "journald" => Copy.new(
          "Logs survive reboots",
          "The journal is stored on disk and capped at 2 GB (journald Storage=persistent, SystemMaxUse=2G), so the logs from before a reboot are still there and can't fill the disk."),
        "libvirt_guests" => Copy.new(
          "VMs shut down cleanly when the host reboots",
          "Harden sets ON_SHUTDOWN=shutdown in /etc/default/libvirt-guests and turns on the libvirt-guests service. Without it, a reboot pulls the plug on every VM, which can damage their disks."),
        "apparmor" => Copy.new(
          "AppArmor is on",
          "If someone breaks into a VM, AppArmor stops them from reaching the rest of the host.",
          "Open the Terminal on this host and run: sudo systemctl enable --now apparmor. If /etc/libvirt/qemu.conf has a line security_driver = \"none\", delete it. Then reboot the host."),
        "nwfilter" => Copy.new(
          "VMs can't pretend to be each other",
          "The clean-traffic filter stops a VM from taking another VM's address on the network.",
          "Open the Terminal on this host and run: sudo systemctl restart libvirtd. That puts the filter back. If it's still missing, reinstall the libvirt-daemon-system package."),
        "libvirt_socket_only" => Copy.new(
          "libvirt isn't on the network",
          "libvirt can start, stop and delete every VM, so it should never listen on the network.",
          "Open the Terminal on this host and run: sudo systemctl disable --now libvirtd-tcp.socket libvirtd-tls.socket. Then check that listen_tcp and listen_tls aren't set to 1 in /etc/libvirt/libvirtd.conf."),
        "vnc_localhost" => Copy.new(
          "VM screens are private",
          "A VM's screen can be opened without a password, so it should only be reachable from the host itself.",
          "Set vnc_listen = \"127.0.0.1\" in /etc/libvirt/qemu.conf on this host, then power each VM off and on so it picks that up. A reboot from inside the VM isn't enough."),
        "empty_passwords" => Copy.new(
          "No account is open without a password",
          "An account with no password at all can log in at the console with just its name.",
          "Open the Terminal on this host and give each account below a password with: sudo passwd NAME. Or lock it with: sudo passwd -l NAME."),
        "storage" => Copy.new(
          "VM disks have a disk of their own",
          "If VM disks fill the system disk, the host itself can stop working.",
          nil,
          "VM disks share the system disk"),
        "accounts" => Copy.new(
          "Passwords on accounts are fine",
          "Your provider's emergency console and sudo still use them. What matters is that SSH doesn't take them, and Harden handles that."),
      }

      STORAGE_ADVICE = "Nothing to fix now. Watch Disk on the Overview tab, and if it passes 80%, add a second disk for VMs from your provider."

      record Summary, items : Array(Item), current : Bool do
        def fixes : Array(Item)
          items.select(&.group.harden?)
        end

        def needs_you : Array(Item)
          items.select(&.group.you?)
        end

        def good_to_know : Array(Item)
          items.select(&.group.info?)
        end

        def fine : Array(Item)
          items.select(&.group.fine?)
        end

        def turned_off : Array(Item)
          items.select(&.group.off?)
        end

        def problems : Int32
          fixes.size + needs_you.size
        end

        def locked_down? : Bool
          problems == 0
        end

        def headline : String
          total = problems
          if total == 0
            return turned_off.empty? ? "This host is locked down." : "Everything you turned on is in place."
          end
          things = total == 1 ? "1 thing to fix" : "#{total} things to fix"
          fixable = fixes.size
          return "#{things}. Harden fixes #{total == 1 ? "it" : "all of them"}." if fixable == total
          return "#{things}. Harden can't fix #{total == 1 ? "it" : "these"}, the steps are below." if fixable == 0
          "#{things}. Harden fixes #{fixable} of them."
        end
      end

      def self.fix_for(check : HostTypes::HardeningCheck) : String
        check.fix || DEFAULT_FIX[check.key]? || "manual"
      end

      def self.current?(checks : Array(HostTypes::HardeningCheck)) : Bool
        !checks.empty? && checks.all?(&.fix)
      end

      def self.group_for(check : HostTypes::HardeningCheck, choices : Choices? = nil) : Group
        fix = fix_for(check)
        return Group::Off if fix == "off"
        return Group::Harden if fix == "revert"
        return Group::Off if choices && choices.turned_off?(check.key) && fix == "harden"
        return Group::Info if fix == "info"
        return Group::Fine if check.ok
        fix == "harden" ? Group::Harden : Group::You
      end

      def self.copy_for(check : HostTypes::HardeningCheck) : Copy
        return COPY["tailscale:missing"] if check.key == "tailscale" && !check.ok
        COPY["#{check.key}:#{fix_for(check)}"]? || COPY[check.key]? || Copy.new(check.label, "")
      end

      def self.item(check : HostTypes::HardeningCheck, choices : Choices? = nil) : Item
        group = group_for(check, choices)
        if group.off?
          return Item.new(check.key, OFF_TITLES[check.key]? || copy_for(check).title, OFF_WHY, nil, check.detail, check.ok, group)
        end
        if fix_for(check) == "revert"
          return Item.new(check.key, REVERT_TITLES[check.key]? || copy_for(check).title, REVERT_WHY, nil, check.detail, check.ok, group)
        end
        copy = copy_for(check)
        title = !check.ok && (bad = copy.bad_title) ? bad : copy.title
        todo = copy.todo
        todo = STORAGE_ADVICE if check.key == "storage" && !check.ok
        Item.new(check.key, title, copy.why, todo, check.detail, check.ok, group)
      end

      def self.build(checks : Array(HostTypes::HardeningCheck), choices : Choices? = nil) : Summary
        Summary.new(checks.map { |check| item(check, choices) }, current?(checks))
      end

      def self.parse(json : String?) : Array(HostTypes::HardeningCheck)?
        return nil if json.nil? || json.empty?
        Array(HostTypes::HardeningCheck).from_json(json)
      rescue JSON::ParseException | TypeCastError
        nil
      end

      def self.needs_hardening?(json : String?, choices : Choices? = nil) : Bool
        checks = parse(json) || return false
        checks.any? { |check| fix_for(check) != "revert" && group_for(check, choices).harden? }
      end

      def self.tailscale?(checks : Array(HostTypes::HardeningCheck)) : Bool?
        if item = checks.find { |check| check.key == "tailscale" }
          return item.ok
        end
        listen = checks.find { |check| check.key == "ssh_tailscale_only" && check.ok }
        return true if listen && listen.detail.matches?(/\b100\.\d+\.\d+\.\d+|fd7a:/)
        nil
      end
    end
  end
end
