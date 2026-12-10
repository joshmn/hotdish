module Hotdish
  module Web
    module Presenters
      module Terminal
        def self.vnc_status(name : String) : {Int32, String}
          vm = Hotdish::VMs::Repo.find_by_name?(name)
          return {404, "no VM named #{name}"} unless vm
          host = Hotdish::Hosts.get?(vm.host_id)
          return {409, "the host for #{name} isn't connected"} unless host && host.online?
          info = host.domain(name)
          return {409, "#{name} isn't defined on its host"} unless info
          return {409, "#{name} isn't running"} unless info.state.up?
          {200, "ok"}
        rescue error : Host::Error
          {409, error.message || "couldn't reach the host"}
        end
      end
    end
  end
end
