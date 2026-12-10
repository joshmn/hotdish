module Hotdish
  module Web
    module Forms
      module HardeningChoices
        def self.parse(body : HTTP::Params) : Hash(String, String)
          policy = Hotdish::HostHardening::Policy
          overrides = {} of String => String
          Hotdish::HostHardening::Policy::SETTINGS.each_key do |key|
            next if key.in?("ssh_allow", "firewall_allow")
            value = (body[key]? || "default").strip
            next if value.empty? || value == "default"
            overrides[key] = policy.normalize(key, value)
          end
          if overrides["ssh_listen"]? == "allowlist"
            overrides["ssh_allow"] = policy.normalize("ssh_allow", body["ssh_allow"]? || "")
          end
          if overrides["firewall"]? == "extra"
            overrides["firewall_allow"] = policy.normalize("firewall_allow", body["firewall_allow"]? || "")
          end
          overrides
        end
      end
    end
  end
end
