require "./records"

module Hotdish
  module Web
    module Presenters
      module NewVmSections
        PATTERNS = {
          "ssh_keys"         => /ssh key/i,
          "addresses"        => /address|ipv4|ipv6|ip pool|gateway/i,
          "private_networks" => /private network/i,
          "firewall"         => /firewall/i,
          "startup"          => /script|baseline/i,
          "password"         => /password/i,
          "protection"       => /protect/i,
        }

        def self.open?(errors : Array(String), key : String) : Bool
          pattern = PATTERNS[key]?
          !pattern.nil? && errors.any?(&.matches?(pattern))
        end

        def self.ssh_keys(form : Forms::CreateForm, keys : Array(SSHKeys::Key)) : String
          return "None saved yet" if keys.empty?
          chosen = keys.select { |key| form.ssh_key_ids.nil? || form.ssh_key_ids.try(&.includes?(key.id)) }
          chosen.empty? ? "None" : chosen.map(&.name).join(", ")
        end

        def self.addresses(form : Forms::CreateForm, next_address : String? = nil) : {String?, String}
          address = form.address || next_address
          lead = address ? nil : "Next free IPv4"
          rest = case form.ip_version
                 when "ipv4" then " only, no IPv6"
                 when "ipv6" then "An IPv6 from the host's block, no IPv4"
                 else             " and an IPv6 from the host's block"
                 end
          extras = (form.extra_ipv4.to_i? || 0) + (form.extra_ipv6.to_i? || 0)
          rest += ", plus #{extras} extra" if extras > 0
          return {nil, rest} if form.ip_version == "ipv6"
          {address, "#{lead}#{rest}"}
        end

        def self.private_networks(form : Forms::CreateForm, choices : Array(PrivateChoice)) : String
          return "None yet" if choices.empty?
          chosen = choices.select { |choice| form.private_network_ids.includes?(choice.id) }
          chosen.empty? ? "None" : chosen.map(&.name).join(", ")
        end

        def self.firewall(form : Forms::CreateForm, firewalls : Array(Firewalls::Firewall)) : String
          chosen = firewalls.select { |firewall| form.firewall_ids.includes?(firewall.id) }
          chosen.empty? ? "None, all incoming traffic" : chosen.map(&.name).join(", ")
        end

        def self.startup(form : Forms::CreateForm, scripts : Array(VMs::Script)) : String
          parts = [] of String
          parts << "Guest baseline" if form.baseline
          parts.concat(scripts.select { |script| form.script_ids.includes?(script.id) }.map(&.name))
          parts.empty? ? "Nothing runs on first boot" : parts.join(", ")
        end

        def self.password(form : Forms::CreateForm) : String
          text = case form.password_mode
                 when "set"      then "Your own"
                 when "generate" then "Generated, shown once"
                 else                 "None, SSH keys only"
                 end
          text += ", SSH logins allowed" if form.ssh_password && form.password_mode != "none"
          text
        end

        def self.protection(form : Forms::CreateForm) : String
          form.protected ? "On" : "Off"
        end
      end
    end
  end
end
