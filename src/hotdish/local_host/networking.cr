require "../host"
require "socket"
require "./helper_command"
require "./inventory"
require "./nwfilter"
require "./network_xml"

module Hotdish
  class LocalHost < Host
    class Networking
      HELPER_TIMEOUT = HelperCommand::TIMEOUT
      VLAN_TIMEOUT   = 3.minutes
      VLAN_RANGE     = 1..4094
      BRIDGE_NAME    = /\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,14}\z/
      property? skip_ip_filter : Bool = ENV["HOTDISH_SKIP_NWFILTER"]? == "1"
      property bridge_filter_switch : String = "/proc/sys/net/bridge/bridge-nf-call-iptables"
      property bridge_filter6_switch : String = "/proc/sys/net/bridge/bridge-nf-call-ip6tables"
      property forward6_dir : String = "/etc/hotdish/vm6"

      def initialize(@name : String, @helper : HelperCommand, @inventory : Inventory)
      end

      def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
        if skip_ip_filter?
          Log.warn { "skipping the traffic filter for #{name}, filtering is switched off on this host" }
          return
        end
        xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        check_filter_addresses!(addresses)
        current = Parsers::DomainXml.find_interface(xml, mac)
        base = Nwfilter.base_for(addresses)
        ensure_base_filters(base)
        if Nwfilter.ours?(current.try(&.filter), name)
          filter = Nwfilter.name_for(name)
          rebase_firewall(filter, base, addresses)
        else
          filter = base
        end
        point_interface(name, xml, mac, filter, addresses)
        if filter != base && (addresses.any?(&.includes?(':')) || forward6_held?(name))
          existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
          sync_forward6(name, addresses, existing.success? ? Nwfilter.rules_of(existing.stdout) : nil)
        end
      end

      def ipv6? : Bool
        true
      end

      def prepare_ipv6(bridge : String, routed : Array(String)) : Nil
        return if routed.empty?
        raise Error.new("#{bridge} isn't a valid bridge name") unless bridge.matches?(BRIDGE_NAME)
        routed.each { |address| raise Error.new("#{address} isn't a valid IPv6 address") unless Socket::IPAddress.valid_v6?(address) }
        command, args = @helper.command(["ipv6-routed", bridge] + routed)
        result = Shell.run(command, args, timeout: HELPER_TIMEOUT)
        return if result.success?
        raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set up routed IPv6 on #{bridge}")
      end

      private def rebase_firewall(filter : String, base : String, addresses : Array(String)) : Nil
        existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
        return unless existing.success?
        current = Nwfilter.base_of(existing.stdout)
        return unless Nwfilter.base?(current)
        return if current == base && (base == Nwfilter::BASE || existing.stdout.includes?("all-ipv6"))
        check_bridge_filtering!(addresses)
        Virsh.run!(["nwfilter-define", "/dev/stdin"], input: Nwfilter.rebase(existing.stdout, base), timeout: Virsh::QUICK)
      end

      private def ensure_base_filters(base : String) : Nil
        return if base == Nwfilter::BASE
        define_filter(Nwfilter::V6_GUARD) { |uuid| Nwfilter.guard_xml(uuid) }
        define_filter(base) { |uuid| Nwfilter.base_xml(base, uuid) }
      end

      private def define_filter(filter : String, & : String? -> String) : Nil
        existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
        uuid = existing.success? ? Nwfilter.uuid(existing.stdout) : nil
        Virsh.run!(["nwfilter-define", "/dev/stdin"], input: yield(uuid), timeout: Virsh::QUICK)
      end

      def set_firewall(name : String, mac : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
        if skip_ip_filter?
          Log.warn { "skipping the firewall for #{name}, filtering is switched off on this host" }
          return
        end
        filter = Nwfilter.name_for(name)
        check_filter_addresses!(addresses)
        rules.try { |list| Nwfilter.validate!(list) }
        xml = Virsh.run!(["dumpxml", "--inactive", name], timeout: Virsh::QUICK).stdout
        current = Parsers::DomainXml.find_interface(xml, mac) || raise Error.new("#{name} has no network interface with MAC #{mac}")
        held = current.filter_ips.empty? ? addresses : current.filter_ips
        base = Nwfilter.base_for(held)
        unless rules
          if current.filter != base || current.filter_ips.empty?
            ensure_base_filters(base)
            point_interface(name, xml, mac, base, held)
          end
          undefine_firewall(filter)
          sync_forward6(name, held, nil)
          return
        end
        check_bridge_filtering!(held)
        ensure_base_filters(base)
        existing = Virsh.run(["nwfilter-dumpxml", filter], timeout: Virsh::QUICK)
        uuid = existing.success? ? Nwfilter.uuid(existing.stdout) : nil
        Virsh.run!(["nwfilter-define", "/dev/stdin"], input: Nwfilter.render(filter, rules, uuid, base), timeout: Virsh::QUICK)
        point_interface(name, xml, mac, filter, held) if current.filter != filter || current.filter_ips.empty?
        sync_forward6(name, held, rules)
      end

      private def forward6_held?(name : String) : Bool
        File.exists?(File.join(forward6_dir, "#{name}.nft"))
      end

      private def sync_forward6(name : String, addresses : Array(String), rules : Array(HostTypes::FirewallRule)?) : Nil
        v6 = addresses.select(&.includes?(':'))
        args = if rules && !v6.empty?
                 ["vm6-firewall", "set", name, v6.join(',')] + Nwfilter.forward_rules(rules)
               elsif forward6_held?(name)
                 ["vm6-firewall", "clear", name]
               end
        return unless args
        command, argv = @helper.command(args)
        result = Shell.run(command, argv, timeout: HELPER_TIMEOUT)
        return if result.success?
        raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set the IPv6 firewall for #{name}")
      end

      def remove_firewall_filter(name : String) : Nil
        undefine_firewall(Nwfilter.name_for(name))
        sync_forward6(name, [] of String, nil)
      rescue error : Host::Error
        Log.warn { "couldn't remove the firewall filter for #{name}: #{error.message}" }
      end

      private def check_filter_addresses!(addresses : Array(String)) : Nil
        raise Error.new("a traffic filter needs at least one IP address") if addresses.empty?
        addresses.each { |address| raise Error.new("#{address} isn't a valid filter address") unless Socket::IPAddress.valid?(address) }
      end

      private def point_interface(name : String, xml : String, mac : String, filter : String, addresses : Array(String)) : Nil
        device = Parsers::DomainXml.with_filter(xml, mac, filter, addresses) || raise Error.new("#{name} has no network interface with MAC #{mac}")
        flags = @inventory.domain_up?(name) ? ["--config", "--live"] : ["--config"]
        Virsh.run!(["update-device", name, "/dev/stdin"] + flags, input: device)
      end

      private def undefine_firewall(filter : String) : Nil
        result = Virsh.run(["nwfilter-undefine", filter], timeout: Virsh::QUICK)
        return if result.success? || filter_missing?(result.stderr)
        raise Virsh.failure(result)
      end

      private def filter_missing?(text : String) : Bool
        text.includes?("no nwfilter with matching name") || text.includes?("Network filter not found")
      end

      private def check_bridge_filtering!(addresses : Array(String) = [] of String) : Nil
        unless switch_on?(bridge_filter_switch)
          raise Error.new("VM firewalls are off on #{@name}. Turn them on under Hosts, #{@name}, Security first. They send every VM's traffic on #{@name} through the host firewall, which is why they're off until you ask for them")
        end
        return unless addresses.any?(&.includes?(':'))
        return if switch_on?(bridge_filter6_switch)
        raise Error.new("#{@name} can't enforce firewalls on IPv6 because IPv6 bridge filtering is off. Update hotdish on #{@name} first. If it's already up to date, Docker or a host firewall drops forwarded IPv6 traffic there")
      end

      private def switch_on?(path : String) : Bool
        File.read(path).strip == "1"
      rescue File::Error
        false
      end

      def ensure_private_network(key : String) : Nil
        bridge = private_bridge(key)
        info = Virsh.run(["net-info", key], timeout: Virsh::QUICK)
        unless info.success?
          raise Virsh.failure(info) unless network_missing?(info.stderr)
          xml = NetworkXML.render(key, bridge)
          Virsh.run!(["net-define", "/dev/stdin"], input: xml, timeout: Virsh::QUICK)
          info = Virsh.run!(["net-info", key], timeout: Virsh::QUICK)
        end
        fields = private_network_fields(info.stdout)
        Virsh.run!(["net-autostart", key], timeout: Virsh::QUICK) unless fields["autostart"]? == "yes"
        Virsh.run!(["net-start", key], timeout: Virsh::QUICK) unless fields["active"]? == "yes"
      end

      def remove_private_network(key : String) : Nil
        private_bridge(key)
        destroy = Virsh.run(["net-destroy", key], timeout: Virsh::QUICK)
        unless destroy.success? || network_missing?(destroy.stderr) || destroy.stderr.includes?("is not active")
          raise Virsh.failure(destroy)
        end
        undefine = Virsh.run(["net-undefine", key], timeout: Virsh::QUICK)
        raise Virsh.failure(undefine) unless undefine.success? || network_missing?(undefine.stderr)
      end

      def attach_private_nic(name : String, key : String, mac : String) : Nil
        private_bridge(key)
        address = private_mac(mac)
        return if domain_macs(name, inactive: true).includes?(address)
        flags = @inventory.domain_up?(name) ? ["--config", "--live"] : ["--config"]
        Virsh.run!(["attach-interface", name, "network", key, "--model", "virtio", "--mac", address] + flags, timeout: Virsh::QUICK)
      end

      def detach_private_nic(name : String, mac : String) : Nil
        address = private_mac(mac)
        configured = domain_macs(name, inactive: true).includes?(address)
        live = @inventory.domain_up?(name) && domain_macs(name, inactive: false).includes?(address)
        return unless configured || live
        flags = [] of String
        flags << "--config" if configured
        flags << "--live" if live
        result = Virsh.run(["detach-interface", name, "network", "--mac", address] + flags, timeout: Virsh::QUICK)
        return if result.success? || result.stderr.includes?("no device found") || result.stderr.includes?("not found")
        raise Virsh.failure(result)
      end

      def ensure_vlan_bridge(bridge : String, vlan : Int32) : String
        raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless VLAN_RANGE.includes?(vlan)
        raise Error.new("#{bridge} isn't a valid bridge name") unless bridge.matches?(BRIDGE_NAME)
        command, args = @helper.command(["vlan-bridge", bridge, vlan.to_s])
        result = Shell.run(command, args, timeout: VLAN_TIMEOUT)
        raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't set up VLAN #{vlan}") unless result.success?
        name = result.stdout.strip.lines.last?.try(&.strip) || ""
        raise Error.new("the helper didn't say which bridge VLAN #{vlan} uses") unless name.matches?(/\Ahdbr\d{1,4}\z/)
        name
      end

      def remove_vlan_bridge(vlan : Int32) : Nil
        raise Error.new("VLAN #{vlan} is out of range, use 1 to 4094") unless VLAN_RANGE.includes?(vlan)
        command, args = @helper.command(["vlan-bridge-remove", vlan.to_s])
        result = Shell.run(command, args, timeout: VLAN_TIMEOUT)
        raise Error.new(result.stderr.strip.lines.last?.try(&.lchop("hotdish-helper: ")).presence || "couldn't remove VLAN #{vlan}") unless result.success?
      end

      private def private_bridge(key : String) : String
        raise Error.new("#{key} isn't a valid private network key") unless key.matches?(/\Ahd-priv-\d+\z/)
        "hdp#{key.lchop("hd-priv-")}"
      end

      private def private_mac(mac : String) : String
        raise Error.new("#{mac} isn't a valid MAC address") unless Parsers::Domiflist::MAC.matches?(mac)
        mac.downcase
      end

      private def network_missing?(text : String) : Bool
        text.includes?("failed to get network") || text.includes?("Network not found")
      end

      private def private_network_fields(text : String) : Hash(String, String)
        fields = {} of String => String
        text.each_line do |line|
          key, separator, value = line.partition(":")
          fields[key.strip.downcase] = value.strip.downcase unless separator.empty?
        end
        fields
      end

      private def domain_macs(name : String, inactive : Bool) : Array(String)
        args = ["domiflist", name]
        args << "--inactive" if inactive
        Parsers::Domiflist.macs(Virsh.run!(args, timeout: Virsh::QUICK).stdout)
      end
    end
  end
end
