module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        record Listing, days : Array(RestoreDay), show : String, visible : Set(Int32), older : Int32, expanded : Bool, backups : Int32, snapshots : Int32 do
          def visible?(point : RestorePoint) : Bool
            visible.includes?(point.position)
          end

          def day_visible?(day : RestoreDay) : Bool
            day.points.any? { |point| visible?(point) }
          end

          def empty? : Bool
            backups + snapshots == 0
          end

          def path(base : String, show : String? = nil, restore : Int64? = nil, expanded : Bool? = nil) : String
            chosen = show || self.show
            params = [] of String
            params << "show=#{chosen}" unless chosen == "all"
            params << "restore=#{restore}" if restore
            params << "older=1" if expanded.nil? ? self.expanded : expanded
            params.empty? ? base : "#{base}?#{params.join("&")}"
          end
        end
      end
    end
  end
end
