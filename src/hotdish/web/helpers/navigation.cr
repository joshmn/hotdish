module Hotdish
  module Web
    module Helpers
      module Navigation
        NAV_GROUPS = {
          "network"          => "network",
          "private_networks" => "network",
          "firewalls"        => "network",
          "images"           => "library",
          "scripts"          => "library",
          "ssh-keys"         => "library",
          "jobs"             => "activity",
          "audit"            => "activity",
          "logs"             => "activity",
          "integrations"     => "settings",
          "defaults"         => "settings",
          "drift"            => "settings",
          "tokens"           => "settings",
          "updates"          => "settings",
          "account"          => "settings",
        }

        def nav_group(nav : String) : String
          NAV_GROUPS.fetch(nav, nav)
        end

        SECTION_TABS = {
          "network"    => {"Network sections", [{"ips", "IP addresses", "/system/network"}, {"private", "Private networks", "/network/private"}, {"firewalls", "Firewalls", "/network/firewalls"}]},
          "library"    => {"Library sections", [{"images", "Images", "/system/images"}, {"scripts", "Startup scripts", "/scripts"}, {"keys", "SSH keys", "/system/ssh-keys"}]},
          "monitoring" => {"Monitoring sections", [{"alerts", "Alerts", "/monitoring"}, {"custom", "Custom metrics", "/monitoring/custom/fleet/0"}, {"checks", "Checks", "/monitoring/checks"}, {"rules", "Rules", "/monitoring/rules"}, {"channels", "Channels", "/monitoring/channels"}]},
          "activity"   => {"Activity sections", [{"jobs", "Jobs", "/jobs"}, {"upcoming", "Upcoming", "/jobs/upcoming"}, {"audit", "Audit log", "/audit"}, {"logs", "Logs", "/system/logs"}]},
        }

        def section_tabs(set : String, current : String) : String
          label, items = SECTION_TABS[set]
          links = items.map { |(key, text, path)| tab_link(text, path, key == current) }.join("\n  ")
          %(<ul class="nav nav-underline border-bottom mb-4 flex-nowrap overflow-x-auto text-nowrap tabs-scroll" data-tabs-scroll aria-label="#{h(label)}">\n  #{links}\n</ul>)
        end

        SETTINGS_NAV = [{"integrations", "Integrations", "/system/integrations"}, {"defaults", "Defaults", "/system/defaults"}, {"tokens", "API tokens", "/system/tokens"}, {"drift", "Drift", "/system/drift"}, {"updates", "Updates", "/system/updates"}, {"account", "Account and 2FA", "/account"}]

        def side_nav(items : Array({String, String, String}), current : String, label : String = "Sections") : String
          links = items.map { |(key, text, path)| tab_link(text, path, key == current) }.join("\n  ")
          %(<ul class="nav nav-pills flex-column gap-1" aria-label="#{h(label)}">\n  #{links}\n</ul>)
        end

        def settings_nav(current : String) : String
          side_nav(SETTINGS_NAV, current, "Settings sections")
        end

        def nav_link(label : String, path : String, active : String, key : String) : String
          is_active = nav_group(active) == key
          css = is_active ? "nav-link active" : "nav-link"
          current = is_active ? %( aria-current="page") : ""
          %(<li class="nav-item"><a class="#{css}" href="#{h(path)}"#{current}>#{h(label)}</a></li>)
        end

        def tab_link(label : String, path : String, active : Bool) : String
          css = active ? "nav-link active" : "nav-link"
          current = active ? %( aria-current="page") : ""
          %(<li class="nav-item"><a class="#{css}" href="#{h(path)}"#{current}>#{h(label)}</a></li>)
        end
      end
    end
  end
end
