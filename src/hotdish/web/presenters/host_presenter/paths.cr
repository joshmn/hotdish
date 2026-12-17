module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class Paths
          def path(id : Int64, tab : String = "overview") : String
            tab = ALIASES.fetch(tab, tab)
            tab == "overview" ? "/hosts/#{id}" : "/hosts/#{id}/#{tab}"
          end

          def redirect_for(id : Int64, tab : String?, query : URI::Params) : String?
            if tab.nil?
              legacy = query["tab"]? || return nil
              return canonical_path(id, legacy, query) || path(id)
            end
            return nil unless tab == "overview" || ALIASES.has_key?(tab) || MOVED.has_key?(tab)
            canonical_path(id, tab, query) || path(id)
          end

          def canonical_path(id : Int64, tab : String, query : URI::Params) : String?
            rest = URI::Params.new
            query.each { |key, value| rest.add(key, value) unless key == "tab" || (key == "month" && MOVED.has_key?(tab)) }
            if moved = moved_path(id, tab, query["month"]?)
              base, hash, anchor = moved.partition('#')
              return rest.empty? ? moved : "#{base}#{base.includes?('?') ? '&' : '?'}#{rest}#{hash}#{anchor}"
            end
            return nil unless page_keys.includes?(tab)
            base = path(id, tab)
            rest.empty? ? base : "#{base}?#{rest}"
          end

          def tab_keys : Array(String)
            TABS.map(&.[0])
          end

          def page_keys : Array(String)
            tab_keys + SETTINGS_SECTIONS.map(&.[0]) + MAINTENANCE_SECTIONS.map(&.[0]) + ALIASES.keys
          end

          def group(tab : String) : String
            return "settings" if SETTINGS_SECTIONS.any? { |(key, _)| key == tab }
            return "maintenance" if MAINTENANCE_SECTIONS.any? { |(key, _)| key == tab } || tab == "maintenance"
            tab
          end

          def settings_items(id : Int64) : Array({String, String, String})
            SETTINGS_SECTIONS.map { |(key, label)| {key, label, path(id, key)} }
          end

          def maintenance_items(id : Int64) : Array({String, String, String})
            MAINTENANCE_SECTIONS.map { |(key, label)| {key, label, path(id, key)} }
          end

          def fresh_path(id : Int64, tab : String) : String
            "/hosts/#{id}/#{tab}/fresh"
          end

          def moved_path(id : Int64, tab : String, month : String? = nil) : String?
            target = MOVED[tab]? || return nil
            base = path(id, target[0])
            base += "#{base.includes?('?') ? '&' : '?'}month=#{URI.encode_www_form(month)}" if month && target[0] == "charts"
            "#{base}##{target[1]}"
          end
        end
      end
    end
  end
end
