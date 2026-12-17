module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class OperatingSystems
          def os_label(image : Hotdish::VMs::Image?) : String
            return "Unknown" unless image
            return "Installed from an ISO" if Hotdish::VMs::GuestOs::ISO_IMAGES.includes?(image.name)
            Hotdish::VMs::Images.label_for(image)
          end

          def os_labels : Hash(Int64, String)
            Hotdish::VMs::Images.all.to_h { |image| {image.id, os_label(image)} }
          end

          def os_json : Array(NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String))
            Hotdish::VMs::Systems.offered.map { |choice| os_entry(choice) }
          end

          def os_entry(choice : Hotdish::VMs::Systems::Choice) : NamedTuple(id: String, label: String, family: String, family_label: String, version: String, username: String, arches: Array(String), default: Bool, custom: Bool, behaves_like: String)
            version = Hotdish::OsProfiles.find?(choice.id).try(&.version) || ""
            {id: choice.id, label: choice.label, family: choice.group, family_label: choice.group_label, version: version,
             username: choice.username, arches: choice.arches, default: choice.default?, custom: choice.custom?, behaves_like: choice.behaves_like}
          end

          def image_note(os_label : String, os_id : String?, host_id : Int64?, host_name : String?, cached : Hash(Int64, Array(String))) : String
            listed = host_id ? cached[host_id]? : nil
            unless host_id && host_name && listed && os_id
              return "The first VM to use #{os_label} on a host waits while that host downloads it."
            end
            return "#{os_label} is already on #{host_name}, so there's no download wait." if listed.includes?(os_id)
            "The first VM using #{os_label} on #{host_name} waits while the host downloads it."
          end

          def os_choices(keep : Hotdish::VMs::Image? = nil) : Array(Hotdish::VMs::Systems::Choice)
            offered = Hotdish::VMs::Systems.offered
            return offered unless keep
            id = Hotdish::VMs::Images.os_id_for(keep)
            return offered if offered.any? { |choice| choice.id == id }
            Hotdish::VMs::Systems.find?(id).try { |choice| offered << choice }
            offered
          end
        end
      end
    end
  end
end
