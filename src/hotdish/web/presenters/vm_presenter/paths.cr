module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Paths
          def path(name : String, suffix : String = "") : String
            "/vms/#{URI.encode_path_segment(name)}#{suffix}"
          end

          def tab_keys : Array(String)
            TABS.map(&.[0])
          end

          def tab?(tab : String?) : Bool
            !tab.nil? && (tab_keys.includes?(tab) || VmPage::TAB_ALIASES.has_key?(tab))
          end

          def tab_path(name : String, tab : String?, section : String? = nil) : String
            return path(name) unless tab && tab?(tab)
            return settings_path(name, "setup") if tab == "run"
            tab = VmPage::TAB_ALIASES.fetch(tab, tab)
            return settings_path(name, section) if tab == "settings"
            tab == "overview" ? path(name) : path(name, "/#{tab}")
          end

          def redirect_for(name : String, tab : String?, section : String?, query : URI::Params) : String?
            if tab.nil?
              legacy = query["tab"]? || return nil
              return path(name) unless tab?(legacy) || MOVED.has_key?(legacy)
              return canonical_path(name, legacy, query["section"]?, query)
            end
            return nil unless tab == "overview" || VmPage::TAB_ALIASES.has_key?(tab) || MOVED.has_key?(tab) || section == SETTINGS_SECTIONS.first[0]
            canonical_path(name, tab, section, query)
          end

          def page_exists?(tab : String?, section : String?) : Bool
            (tab.nil? || tab_keys.includes?(tab)) && (section.nil? || section_keys.includes?(section))
          end

          def canonical_path(name : String, tab : String, section : String?, query : URI::Params) : String
            rest = URI::Params.new
            query.each { |key, value| rest.add(key, value) unless key == "tab" || key == "section" || (key == "month" && MOVED.has_key?(tab)) }
            if moved = moved_path(name, tab, query["month"]?)
              base, hash, anchor = moved.partition('#')
              return rest.empty? ? moved : "#{base}#{base.includes?('?') ? '&' : '?'}#{rest}#{hash}#{anchor}"
            end
            base = tab_path(name, tab, section)
            rest.empty? ? base : "#{base}?#{rest}"
          end

          def view_match?(row : VmRow, view : String) : Bool
            case view
            when "running"   then row.state == "running"
            when "stopped"   then row.state == "shut_off"
            when "attention" then row.needs_attention?
            else                  true
            end
          end

          def query_match?(row : VmRow, query : String) : Bool
            return true if query.empty?
            needle = query.downcase
            vm = row.vm
            [vm.name, vm.ip_address, vm.ipv6_address, vm.tailscale_ip].any? { |value| value.try(&.downcase.includes?(needle)) }
          end

          def section_keys : Array(String)
            SETTINGS_SECTIONS.map(&.[0])
          end

          def settings_section(section : String?) : String
            section && section_keys.includes?(section) ? section : SETTINGS_SECTIONS.first[0]
          end

          def settings_path(name : String, section : String? = nil, anchor : String? = nil) : String
            section = settings_section(section)
            suffix = section == SETTINGS_SECTIONS.first[0] ? "/settings" : "/settings/#{section}"
            path(name, anchor ? "#{suffix}##{anchor}" : suffix)
          end

          def moved_path(name : String, tab : String, month : String? = nil) : String?
            target = MOVED[tab]? || return nil
            query = month ? "?#{HTTP::Params.encode({"month" => month})}" : ""
            path(name, "/#{target[0]}#{query}##{target[1]}")
          end
        end
      end
    end
  end
end
