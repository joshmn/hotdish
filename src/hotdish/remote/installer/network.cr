require "json"
require "yaml"
require "./request"

module Hotdish
  module Remote
    class Installer
      class Network
        BRIDGE_NAME      = "br0"
        NETPLAN_FILE     = "/etc/netplan/60-hotdish-bridge.yaml"
        CLOUD_INIT_FLAG  = "/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
        ROLLBACK_PATH    = "/root/hotdish-bridge-rollback.sh"
        ROLLBACK_UNIT    = "hotdish-bridge-rollback"
        APPLY_UNIT       = "hotdish-bridge-apply"
        ROLLBACK_SECONDS = 180
        APPLY_DELAY      =   5
        SCHEDULED_MARKER = "hotdish-bridge-scheduled"
        NIC_FORMAT       = /\A[A-Za-z0-9_.-]{1,15}\z/
        FILE_FORMAT      = /\A[A-Za-z0-9_.-]+\.yaml\z/
        PATH_LINE        = "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        FALLBACK_DNS     = ["1.1.1.1", "9.9.9.9"]

        CLOUD_INIT_CONTENT = "network: {config: disabled}\n"

        ROUTE_COMMAND = "ip -j route show default"

        record Route, to : String, via : String, on_link : Bool, metric : Int32?

        record State,
          nic : String,
          mac : String,
          dhcp4 : Bool,
          dhcp6 : Bool,
          dhcp_identifier : String?,
          original_ip : String?,
          addresses : Array(String),
          routes : Array(Route),
          nameservers : Array(String),
          search : Array(String),
          files : Array(String) do
          def primary_ip : String?
            original_ip
          end

          def static? : Bool
            !dhcp4
          end

          def describe : String
            if dhcp4
              "#{nic} gets its address by DHCP"
            else
              "#{nic} has the fixed address #{addresses.join(", ")}"
            end
          end
        end

        def self.read_command(nic : String) : String
          "sh -c #{Process.quote_posix(read_script(nic))}"
        end

        def self.read_script(nic : String) : String
          raise Failure.new("the network card has an odd name (#{nic}), stopping") unless nic.matches?(NIC_FORMAT)
          quoted = Process.quote_posix(nic)
          <<-SH
            S=""
            [ "$(id -u)" = 0 ] || S="sudo -n"
            echo "@@addr"
            ip -j -d addr show dev #{quoted}
            echo "@@route4"
            ip -j -4 route show
            echo "@@route6"
            ip -j -6 route show
            echo "@@dns"
            resolvectl dns #{quoted} 2>/dev/null
            echo "@@resolv"
            cat /run/systemd/resolve/resolv.conf 2>/dev/null
            echo "@@links"
            ip -j -d link show
            echo "@@direct"
            if command -v virsh >/dev/null 2>&1; then
              for d in $($S virsh -c qemu:///system list --all --name 2>/dev/null); do
                $S virsh -c qemu:///system dumpxml --inactive "$d" 2>/dev/null | grep -Eq "<source dev=['\\"]#{nic}['\\"]" && echo "$d"
              done
            fi
            echo "@@netplan"
            for f in /etc/netplan/*.yaml; do
              [ -f "$f" ] || continue
              echo "@@file $f"
              $S cat "$f"
            done
            exit 0
            SH
        end

        def self.default_nic(route_json : String) : String
          routes = JSON.parse(route_json.strip.presence || "[]").as_a? || [] of JSON::Any
          candidates = routes.select { |route| route["dst"]?.try(&.as_s?) == "default" && route["dev"]?.try(&.as_s?) }
          best = candidates.min_by? { |route| route["metric"]?.try(&.as_i?) || 0 }
          nic = best.try { |route| route["dev"].as_s }
          raise Failure.new("this host has no default network route, so Hot Dish can't tell which network card to move onto a bridge") unless nic
          nic
        rescue JSON::ParseException
          raise Failure.new("couldn't read the host's network routes")
        end

        def self.sections(output : String) : Hash(String, String)
          result = {} of String => String
          current = nil
          buffer = IO::Memory.new
          output.each_line(chomp: false) do |line|
            if line.starts_with?("@@") && !line.starts_with?("@@file ")
              current.try { |key| result[key] = buffer.to_s }
              current = line.strip.lchop("@@")
              buffer = IO::Memory.new
            else
              buffer << line
            end
          end
          current.try { |key| result[key] = buffer.to_s }
          result
        end

        def self.netplan_files(text : String) : Hash(String, String)
          files = {} of String => String
          name = nil
          buffer = IO::Memory.new
          text.each_line(chomp: false) do |line|
            if line.starts_with?("@@file ")
              name.try { |value| files[value] = buffer.to_s }
              name = line.strip.lchop("@@file ")
              buffer = IO::Memory.new
            else
              buffer << line
            end
          end
          name.try { |value| files[value] = buffer.to_s }
          files
        end

        def self.read(nic : String, output : String) : State
          parts = sections(output)
          link = parse_array(parts["addr"]? || "", "the network card's addresses").first? || raise Failure.new("couldn't read #{nic}'s addresses")
          mac = link["address"]?.try(&.as_s?).try(&.downcase) || raise Failure.new("#{nic} has no hardware address, so it can't be moved onto a bridge")
          raise Failure.new("#{nic} isn't a plain ethernet card (it's #{link["link_type"]?.try(&.as_s?) || "something else"}), so Hot Dish can't move it onto a bridge safely") unless link["link_type"]?.try(&.as_s?) == "ether"
          if kind = link["linkinfo"]?.try(&.["info_kind"]?).try(&.as_s?)
            raise Failure.new("#{nic} is a #{kind} device, not a plain network card. Hot Dish can't move it onto a bridge safely. Create the bridge yourself")
          end
          check_in_use(nic, link, parts)
          infos = link["addr_info"]?.try(&.as_a?) || [] of JSON::Any
          addresses = [] of String
          infos.each do |info|
            next unless info["scope"]?.try(&.as_s?) == "global"
            next if info["dynamic"]?.try(&.as_bool?) || info["temporary"]?.try(&.as_bool?)
            local = info["local"]?.try(&.as_s?)
            prefix = info["prefixlen"]?.try(&.as_i?)
            addresses << "#{local}/#{prefix}" if local && prefix
          end
          has_dynamic = infos.any? { |info| info["family"]?.try(&.as_s?) == "inet" && info["dynamic"]?.try(&.as_bool?) }
          plan = netplan_for(nic, mac, netplan_files(output.partition("@@netplan\n")[2]? || ""))
          raise Failure.new("couldn't find a netplan file that sets up #{nic}, so this host's network isn't managed the way Hot Dish expects. Create the bridge yourself") if plan.files.empty?
          original_ip = infos.find { |info| info["family"]?.try(&.as_s?) == "inet" && info["scope"]?.try(&.as_s?) == "global" }.try(&.["local"]?).try(&.as_s?)
          dhcp4 = plan.dhcp4.nil? ? has_dynamic : plan.dhcp4.not_nil!
          if !dhcp4 && addresses.empty?
            raise Failure.new("#{nic} has no fixed address and isn't set to use DHCP, so Hot Dish doesn't know what to copy onto the bridge")
          end
          routes = dhcp4 ? [] of Route : static_routes(nic, addresses, parts)
          if !dhcp4 && routes.none? { |route| route.to.in?("0.0.0.0/0", "::/0") }
            raise Failure.new("#{nic} has fixed addresses but no default route, so Hot Dish can't safely copy it onto a bridge")
          end
          nameservers, search = dhcp4 ? {[] of String, [] of String} : dns(parts)
          State.new(nic, mac, dhcp4, plan.dhcp6, plan.dhcp_identifier, original_ip, addresses, routes, nameservers, search, plan.files)
        end

        STACKED_KINDS = {"macvtap", "macvlan", "ipvlan", "ipvtap", "vlan"}

        def self.check_in_use(nic : String, link : JSON::Any, parts : Hash(String, String)) : Nil
          if master = link["master"]?.try(&.as_s?)
            raise Failure.new("#{nic} is already part of #{master}. Hot Dish can't change that safely")
          end
          stacked = stacked_on(nic, parts["links"]? || "")
          domains = direct_domains(parts["direct"]? || "")
          return if stacked.empty? && domains.empty?
          reasons = [] of String
          unless stacked.empty?
            reasons << "#{stacked.map { |(name, kind)| "#{name} (#{kind})" }.join(", ")} #{stacked.size == 1 ? "sits" : "sit"} on it"
          end
          unless domains.empty?
            reasons << "the VM#{domains.size == 1 ? "" : "s"} #{domains.join(", ")} #{domains.size == 1 ? "is" : "are"} set up to use it directly"
          end
          raise Failure.new("#{nic} is in use: #{reasons.join(", and ")}. A network card can't join a bridge while something else holds it, so moving it would cut this host off the network. Nothing was changed. Move those VMs onto a bridge first, or create the bridge yourself")
        end

        def self.stacked_on(nic : String, text : String) : Array({String, String})
          parse_array(text, "the host's network links").compact_map do |entry|
            next unless entry["link"]?.try(&.as_s?) == nic
            kind = entry["linkinfo"]?.try(&.["info_kind"]?).try(&.as_s?)
            name = entry["ifname"]?.try(&.as_s?)
            {name, kind} if name && kind && STACKED_KINDS.includes?(kind)
          end
        end

        def self.direct_domains(text : String) : Array(String)
          text.lines.map(&.strip).reject(&.empty?).select(&.matches?(/\A[A-Za-z0-9_.+:-]+\z/))
        end

        record Plan, dhcp4 : Bool?, dhcp6 : Bool, dhcp_identifier : String?, files : Array(String)

        def self.netplan_for(nic : String, mac : String, files : Hash(String, String)) : Plan
          dhcp4 = nil
          dhcp6 = false
          identifier = nil
          moving = [] of String
          files.each do |path, content|
            base = File.basename(path)
            next unless base.matches?(FILE_FORMAT)
            document = begin
              YAML.parse(content)
            rescue YAML::ParseException
              raise Failure.new("couldn't read #{path}, so Hot Dish can't tell whether it sets up #{nic}")
            end
            network = yget(document, "network").try(&.as_h?) || next
            ethernets = yget(network, "ethernets").try(&.as_h?) || {} of YAML::Any => YAML::Any
            matched = false
            others = false
            ethernets.each do |key, entry|
              if entry_matches?(key.as_s, entry, nic, mac)
                matched = true
                if value = yget(entry, "dhcp4").try(&.raw)
                  dhcp4 = value == true || value == "yes" || value == "true"
                end
                dhcp6 = true if yget(entry, "dhcp6").try(&.raw) == true
                identifier = yget(entry, "dhcp-identifier").try(&.as_s?) || identifier
              else
                others = true
              end
            end
            ["bridges", "bonds"].each do |kind|
              (yget(network, kind).try(&.as_h?) || {} of YAML::Any => YAML::Any).each do |name, entry|
                members = yget(entry, "interfaces").try(&.as_a?).try(&.map(&.to_s)) || [] of String
                raise Failure.new("#{nic} is already part of #{name} in #{path}. Hot Dish can't change that safely") if members.includes?(nic)
              end
            end
            (yget(network, "vlans").try(&.as_h?) || {} of YAML::Any => YAML::Any).each do |name, entry|
              raise Failure.new("#{nic} carries the vlan #{name} in #{path}. Hot Dish can't change that safely") if yget(entry, "link").try(&.as_s?) == nic
            end
            next unless matched
            if others
              raise Failure.new("#{path} sets up #{nic} and other network cards too. Hot Dish can't split it safely, so create the bridge yourself")
            end
            moving << base
          end
          Plan.new(dhcp4, dhcp6, identifier, moving)
        end

        def self.entry_matches?(key : String, entry : YAML::Any, nic : String, mac : String) : Bool
          match = yget(entry, "match").try(&.as_h?)
          return key == nic unless match
          if name = yget(YAML::Any.new(match), "name").try(&.as_s?)
            return true if glob?(name, nic)
          end
          if wanted = yget(YAML::Any.new(match), "macaddress").try(&.as_s?)
            return true if wanted.downcase == mac
          end
          false
        end

        def self.yget(node : YAML::Any | Hash(YAML::Any, YAML::Any), key : String) : YAML::Any?
          hash = node.is_a?(Hash) ? node : node.as_h?
          hash.try(&.[YAML::Any.new(key)]?)
        end

        def self.glob?(pattern : String, text : String) : Bool
          Regex.new("\\A" + Regex.escape(pattern).gsub("\\*", ".*").gsub("\\?", ".") + "\\z").matches?(text)
        end

        def self.parse_array(text : String, what : String) : Array(JSON::Any)
          JSON.parse(text.strip.presence || "[]").as_a? || [] of JSON::Any
        rescue JSON::ParseException
          raise Failure.new("couldn't read #{what} from the host")
        end

        def self.static_routes(nic : String, addresses : Array(String), parts : Hash(String, String)) : Array(Route)
          list = [] of Route
          {"route4" => false, "route6" => true}.each do |key, v6|
            parse_array(parts[key]? || "", "the host's routes").each do |route|
              next unless route["dev"]?.try(&.as_s?) == nic
              gateway = route["gateway"]?.try(&.as_s?) || next
              protocol = route["protocol"]?.try(&.as_s?)
              next unless protocol.nil? || protocol.in?("static", "boot")
              destination = route["dst"]?.try(&.as_s?) || next
              to = destination == "default" ? (v6 ? "::/0" : "0.0.0.0/0") : destination
              flagged = route["flags"]?.try(&.as_a?).try(&.any? { |flag| flag.as_s? == "onlink" }) || false
              outside = addresses.none? { |cidr| in_subnet?(gateway, cidr) }
              list << Route.new(to, gateway, flagged || outside, route["metric"]?.try(&.as_i?))
            end
          end
          list
        end

        def self.dns(parts : Hash(String, String)) : {Array(String), Array(String)}
          servers = [] of String
          (parts["dns"]? || "").each_line do |line|
            list = line.partition(':')[2]
            servers.concat(list.split.select { |token| token.matches?(/\A[0-9a-fA-F:.]+\z/) && token.matches?(/[.:]/) })
          end
          search = [] of String
          (parts["resolv"]? || "").each_line do |line|
            words = line.strip.split
            next if words.empty?
            if words[0] == "nameserver" && words[1]? && servers.empty?
              servers << words[1] if words[1].matches?(/\A[0-9a-fA-F:.]+\z/)
            elsif words[0] == "search"
              search.concat(words[1..].select(&.matches?(/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/)))
            end
          end
          servers = FALLBACK_DNS.dup if servers.empty?
          {servers.uniq, search.uniq}
        end

        def self.in_subnet?(ip : String, cidr : String) : Bool
          address, _, length = cidr.partition('/')
          prefix = length.to_i? || return false
          left = octets(ip) || return false
          right = octets(address) || return false
          return false if left.size != right.size || prefix > left.size * 8
          whole = prefix // 8
          remainder = prefix % 8
          return false unless left[0, whole] == right[0, whole]
          return true if remainder == 0
          mask = (0xff << (8 - remainder)) & 0xff
          (left[whole] & mask) == (right[whole] & mask)
        end

        def self.octets(text : String) : Array(UInt8)?
          if text.includes?(':')
            head, separator, tail = text.partition("::")
            front = head.split(':').reject(&.empty?)
            back = tail.split(':').reject(&.empty?)
            return nil if front.size + back.size > 8 || (separator.empty? && front.size != 8)
            groups = front + ["0"] * (8 - front.size - back.size) + back
            result = [] of UInt8
            groups.each do |group|
              value = group.to_i?(16) || return nil
              return nil if value > 0xffff
              result << (value >> 8).to_u8 << (value & 0xff).to_u8
            end
            result
          else
            parts = text.split('.')
            return nil unless parts.size == 4
            parts.map { |part| part.to_u8? || (return nil) }
          end
        end

        def self.netplan_yaml(state : State, bridge : String = BRIDGE_NAME) : String
          io = IO::Memory.new
          io << "network:\n"
          io << "  version: 2\n"
          io << "  renderer: networkd\n"
          io << "  ethernets:\n"
          io << "    #{state.nic}:\n"
          io << "      dhcp4: false\n"
          io << "      dhcp6: false\n"
          io << "      accept-ra: false\n"
          io << "  bridges:\n"
          io << "    #{bridge}:\n"
          io << "      interfaces: [#{state.nic}]\n"
          io << "      macaddress: \"#{state.mac}\"\n"
          if state.dhcp4
            io << "      dhcp4: true\n"
            io << "      dhcp6: #{state.dhcp6}\n"
            io << "      dhcp-identifier: #{state.dhcp_identifier}\n" if state.dhcp_identifier
          else
            io << "      dhcp4: false\n"
            io << "      dhcp6: false\n"
            io << "      addresses:\n"
            state.addresses.each { |address| io << "        - \"#{address}\"\n" }
            io << "      routes:\n"
            state.routes.each do |route|
              io << "        - to: \"#{route.to}\"\n"
              io << "          via: \"#{route.via}\"\n"
              io << "          on-link: true\n" if route.on_link
              io << "          metric: #{route.metric}\n" if route.metric
            end
            io << "      nameservers:\n"
            io << "        addresses: [#{state.nameservers.join(", ")}]\n"
            io << "        search: [#{state.search.join(", ")}]\n" unless state.search.empty?
          end
          io << "      parameters:\n"
          io << "        stp: false\n"
          io << "        forward-delay: 0\n"
          io.to_s
        end

        def self.backup_dir(timestamp : Int64) : String
          "/etc/netplan/hotdish-backup-#{timestamp}"
        end

        def self.rollback_script(state : State, timestamp : Int64, bridge : String = BRIDGE_NAME) : String
          backup = backup_dir(timestamp)
          lines = [
            "#!/bin/sh",
            PATH_LINE,
            "B=#{Process.quote_posix(backup)}",
          ]
          state.files.each do |file|
            lines << "[ -e \"$B/#{file}\" ] && mv -f \"$B/#{file}\" \"/etc/netplan/#{file}\""
          end
          lines << "rm -f #{NETPLAN_FILE}"
          lines << "if [ -e \"$B/cloud-init-disable.bak\" ]; then cp -a \"$B/cloud-init-disable.bak\" #{CLOUD_INIT_FLAG}; elif [ -e \"$B/cloud-init-flag-created\" ]; then rm -f #{CLOUD_INIT_FLAG}; fi"
          lines << "rm -f \"$B/cloud-init-disable.bak\" \"$B/cloud-init-flag-created\""
          lines << "rmdir \"$B\" 2>/dev/null"
          lines << "[ \"${HOTDISH_NO_APPLY:-0}\" = 1 ] && exit 0"
          lines << "ip link del #{bridge} 2>/dev/null"
          lines << "netplan apply"
          lines << "exit 0"
          lines.join("\n") + "\n"
        end

        def self.apply_script(state : State, timestamp : Int64, stage : String, bridge : String = BRIDGE_NAME) : String
          backup = backup_dir(timestamp)
          q = ->(text : String) { Process.quote_posix(text) }
          lines = [
            "#!/bin/sh",
            PATH_LINE,
            "B=#{q.call(backup)}",
            "STAGE=#{q.call(stage)}",
            "restore() { HOTDISH_NO_APPLY=1 sh \"$STAGE/rollback.sh\"; rm -f #{ROLLBACK_PATH}; }",
            "must() { \"$@\" || { echo \"hotdish: that step failed, putting the network files back: $*\" >&2; restore; exit 1; }; }",
            "must install -d -m 0700 \"$B\"",
            "must install -m 0700 \"$STAGE/rollback.sh\" #{ROLLBACK_PATH}",
            "if [ -d /etc/cloud ]; then if [ -e #{CLOUD_INIT_FLAG} ]; then must cp -a #{CLOUD_INIT_FLAG} \"$B/cloud-init-disable.bak\"; else must touch \"$B/cloud-init-flag-created\"; fi; fi",
          ]
          state.files.each do |file|
            lines << "must mv \"/etc/netplan/#{file}\" \"$B/#{file}\""
          end
          lines << "must install -m 0600 \"$STAGE/bridge.yaml\" #{NETPLAN_FILE}"
          lines << "if [ -d /etc/cloud ] && [ ! -e #{CLOUD_INIT_FLAG} ]; then must install -d -m 0755 /etc/cloud/cloud.cfg.d; must install -m 0644 \"$STAGE/cloud-init.cfg\" #{CLOUD_INIT_FLAG}; fi"
          lines << "must netplan generate"
          lines << "must systemd-run --quiet --unit=#{ROLLBACK_UNIT} --on-active=#{ROLLBACK_SECONDS} /bin/sh #{ROLLBACK_PATH}"
          lines << "systemd-run --quiet --unit=#{APPLY_UNIT} --on-active=#{APPLY_DELAY} \"$(command -v netplan)\" apply || { systemctl stop #{ROLLBACK_UNIT}.timer #{ROLLBACK_UNIT}.service; restore; echo \"hotdish: couldn't schedule the network change\" >&2; exit 1; }"
          lines << "echo #{SCHEDULED_MARKER}"
          lines.join("\n") + "\n"
        end

        def self.stop_rollback_command : String
          "systemctl stop #{ROLLBACK_UNIT}.timer 2>/dev/null; systemctl stop #{ROLLBACK_UNIT}.service 2>/dev/null; rm -f #{ROLLBACK_PATH} && ! systemctl is-active --quiet #{ROLLBACK_UNIT}.timer"
        end

        def self.verify_command(nic : String, bridge : String = BRIDGE_NAME) : String
          "sh -c #{Process.quote_posix(verify_script(nic, bridge))}"
        end

        def self.verify_script(nic : String, bridge : String = BRIDGE_NAME) : String
          raise Failure.new("the network card has an odd name (#{nic}), stopping") unless nic.matches?(NIC_FORMAT)
          [
            "echo @@addr; ip -j addr show dev #{bridge}",
            "echo @@route4; ip -j -4 route show default",
            "echo @@route6; ip -j -6 route show default",
            "echo @@port; ip -j link show dev #{nic}",
            "echo @@bridge; ip -j link show dev #{bridge}",
            "echo @@gateway",
            "gw=$(ip -4 route show default dev #{bridge} | awk '{print $3; exit}')",
            "if [ -n \"$gw\" ]; then echo \"gw $gw\"; if command -v ping >/dev/null 2>&1; then ping -c1 -W2 -I #{bridge} \"$gw\" >/dev/null 2>&1 && echo ping-ok || echo ping-failed; else echo ping-missing; fi; ip -j neigh show \"$gw\" dev #{bridge}; fi",
            "exit 0",
          ].join("; ")
        end

        def self.verify(state : State, output : String, bridge : String = BRIDGE_NAME) : String?
          parts = sections(output)
          infos = parse_array(parts["addr"]? || "", "the bridge's addresses").first?.try(&.["addr_info"]?).try(&.as_a?) || [] of JSON::Any
          have = infos.compact_map { |info| info["local"]?.try(&.as_s?) }
          expected = state.primary_ip
          if expected
            return "#{bridge} doesn't have the address #{expected}" unless have.includes?(expected)
          elsif have.none?(&.includes?('.'))
            return "#{bridge} didn't get an IPv4 address"
          end
          routes = (parse_array(parts["route4"]? || "", "routes") + parse_array(parts["route6"]? || "", "routes"))
          unless routes.any? { |route| route["dev"]?.try(&.as_s?) == bridge }
            return "#{bridge} doesn't carry the default route"
          end
          link_problem(state, parts, bridge) || gateway_problem(parts["gateway"]? || "", bridge)
        end

        def self.link_problem(state : State, parts : Hash(String, String), bridge : String) : String?
          port = parse_array(parts["port"]? || "", "the network card's state").first?
          return "couldn't read #{state.nic}'s state" unless port
          return "#{state.nic} isn't part of #{bridge}" unless port["master"]?.try(&.as_s?) == bridge
          link = parse_array(parts["bridge"]? || "", "the bridge's state").first?
          return "couldn't read #{bridge}'s state" unless link
          flags = link["flags"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          return "#{bridge} has no link" unless flags.includes?("LOWER_UP")
          nil
        end

        def self.gateway_problem(text : String, bridge : String) : String?
          lines = text.lines.map(&.strip).reject(&.empty?)
          gateway = lines.find(&.starts_with?("gw ")).try(&.lchop("gw ").strip)
          return unless gateway
          return if lines.includes?("ping-ok") || lines.includes?("ping-missing")
          json = lines.reject { |line| line.starts_with?("gw ") || line.starts_with?("ping-") }.join
          neighbors = parse_array(json, "the gateway's neighbor entry")
          resolved = neighbors.any? do |entry|
            states = entry["state"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
            entry["lladdr"]?.try(&.as_s?) && (states & ["FAILED", "INCOMPLETE"]).empty?
          end
          resolved ? nil : "the gateway #{gateway} doesn't answer on #{bridge}"
        end
      end
    end
  end
end
