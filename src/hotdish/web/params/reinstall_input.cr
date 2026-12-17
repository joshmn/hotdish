module Hotdish
  module Web
    module Params
      class ReinstallInput
        def reinstall(fields : Fields) : Hotdish::VMs::Service::ReinstallParams
          sent_scripts = fields.has_key?("script_ids") || fields.has_key?("script_id") || fields.has_key?("script") || !Params.text(fields, "scripts_sent").nil?
          baseline = Params.text(fields, "baseline")
          Hotdish::VMs::Service::ReinstallParams.new(
            image_id: References.new.image_id(fields),
            os: Params.text(fields, "os"),
            script_ids: sent_scripts ? References.new.script_ids(fields) : nil,
            baseline: baseline ? Params.bool(baseline, true) : nil,
            ssh_key_ids: References.new.ssh_key_ids(fields),
            delete_disks: Params.bool(Params.text(fields, "delete_disks", "delete_extra_disks"), false)
          )
        end
      end
    end
  end
end
