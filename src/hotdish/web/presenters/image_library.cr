module Hotdish
  module Web
    module Presenters
      module ImageLibrary
        record HostChoice, id : Int64, name : String, live : Host?
        PATH = "/system/images"

        def self.library_json : NamedTuple
          {
            default: Hotdish::VMs::Systems.default_id,
            systems: Hotdish::VMs::Systems.all,
            custom:  custom_list,
          }
        end

        def self.custom_list : Array
          users = Hotdish::VMs::CustomImages.users_by_image
          Hotdish::VMs::CustomImages.all.map { |image| custom_json(image, users.fetch(image.id, [] of String)) }
        end

        def self.custom_json(image : Hotdish::VMs::Image, used_by : Array(String) = Hotdish::VMs::CustomImages.users(image)) : NamedTuple
          algorithm, _, hex = image.checksum.partition(':')
          {
            id:           image.name,
            name:         Hotdish::VMs::Images.label_for(image),
            url:          image.source_url,
            checksum:     hex,
            algorithm:    algorithm,
            arch:         image.arch,
            behaves_like: image.behaves_like,
            username:     image.default_username,
            enabled:      image.enabled?,
            file:         image.file_name,
            created_by:   image.created_by,
            created_at:   image.created_at,
            updated_at:   image.updated_at,
            used_by:      used_by,
          }
        end

        def self.hosts : Array(HostChoice)
          Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY name", as: {Int64, String}).map do |(id, name)|
            HostChoice.new(id, name, Hotdish::Hosts.get?(id))
          end
        end

        def self.host_path(host_id : Int64) : String
          "#{PATH}?host=#{host_id}#servers"
        end
      end
    end
  end
end
