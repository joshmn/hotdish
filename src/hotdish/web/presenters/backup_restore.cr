require "./backups_presenter"

module Hotdish
  module Web
    module Presenters
      record BackupRestore,
        panel : BackupsPresenter::RestorePanel,
        protected : Bool,
        ready : Bool,
        can_new : Bool,
        hosts : Array(Host),
        available_hosts : Bool,
        estimates : String,
        fallback : String,
        estimate : String do
        record Host, id : Int64, label : String, available : Bool

        def self.build(panel : BackupsPresenter::RestorePanel) : self
          vm = panel.vm
          hosts = panel.hosts.map do |choice|
            label = if reason = choice.reason
                      "#{choice.name}, #{reason}"
                    elsif vm && choice.id == vm.host_id
                      "#{choice.name}, same as now"
                    else
                      choice.name
                    end
            Host.new(choice.id, label, choice.available?)
          end
          fallback = "Downloads #{Web.bytes(panel.target.bytes)} and rebuilds the disk."
          new(panel, vm.try(&.protected?) || false, panel.ready?, panel.can_new?, hosts, !panel.available_hosts.empty?, panel.target.estimates.to_json, fallback, panel.target.estimates[panel.target.host_id]? || fallback)
        end
      end
    end
  end
end
