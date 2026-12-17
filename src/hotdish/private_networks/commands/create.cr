module Hotdish
  module PrivateNetworks
    module Commands
      class Create
        def initialize(@host_id : Int64, @name : String, @actor : Audit::Actor)
        end

        def call : Network
          name = @name
          name = name.strip.downcase
          host_name = JoinRequirements.new.host_name_for(@host_id)
          raise ValidationError.new("give the network a name") if name.empty?
          unless Service::NAME_PATTERN.matches?(name)
            raise ValidationError.new("a network name starts with a letter and uses only lowercase letters, numbers and dashes, up to 31 characters")
          end
          raise ValidationError.new("#{host_name} already has a private network called #{name}") if Repo.find_by_name?(@host_id, name)
          host = Hosts.get(@host_id)
          network = begin
            Repo.insert(@host_id, name)
          rescue error : SQLite3::Exception
            raise ValidationError.new("#{host_name} already has a private network called #{name}") if VMs.unique_violation?(error)
            raise error
          end
          details = {"id" => network.id.to_s, "host" => host_name, "cidr" => network.cidr}
          begin
            host.ensure_private_network(network.key)
          rescue error
            Repo.delete(network.id)
            Audit.record("private_network.create", @actor, name, details.merge({"error" => error.message.to_s}), Audit::Result::Failed)
            raise error
          end
          Audit.record("private_network.create", @actor, name, details)
          network
        end
      end
    end
  end
end
