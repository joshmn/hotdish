module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class SchedulePaths
          def vm_tab_path(name : String) : String
            "/vms/#{URI.encode_path_segment(name)}/protect"
          end

          def schedule_anchor(name : String) : String
            "#{vm_tab_path(name)}#schedule"
          end

          def schedule_path(name : String) : String
            "/backups/vms/#{URI.encode_path_segment(name)}"
          end
        end
      end
    end
  end
end
