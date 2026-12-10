require "../../hosts/backup_credentials"
require "./host_resource_controller"
require "../../vms/intake"
require "../../vms/host_defaults"
require "../../remote/controller"

module Hotdish
  module Web
    module Controllers
      class HostSettingsController < HostResourceController
        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :post, "/hosts/:id/s3", HostSettingsController, :save_s3
            route :post, "/hosts/:id/new-vms", HostSettingsController, :save_new_vms
            route :post, "/hosts/:id/vm-defaults", HostSettingsController, :save_vm_defaults
            route :patch, "/api/v1/hosts/:id", HostSettingsController, :api_update
          end
        end

        def api_update : String
          Api.call(context) do
            row = find_api() || raise Hotdish::VMs::NotFoundError.new("that host doesn't exist")
            fields = Params.from_request(context)
            accepts = Params.text(fields, "accepts_new_vms")
            memory = Params.text(fields, "return_memory")
            cpu_given = fields.has_key?("cpu_mode")
            if accepts.nil? && memory.nil? && !cpu_given
              raise Hotdish::VMs::ValidationError.new("say what to change: accepts_new_vms or return_memory as true or false, or cpu_mode as host-model, host-passthrough or empty for the default")
            end
            accepts_value = accepts.try { |raw| Params.bool(raw, true) }
            memory_value = memory.try { |raw| Params.bool(raw, true) }
            cpu_mode = Params.text(fields, "cpu_mode").presence
            Hotdish::VMs::HostDefaults.check_cpu_mode!(cpu_mode) if cpu_given
            accepts_value.try { |value| Hotdish::VMs::Intake.set(row.id, value, actor(context)) }
            memory_value.try { |value| Hotdish::VMs::HostDefaults.set_return_memory(row.id, value, actor(context)) }
            Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, cpu_mode, actor(context)) if cpu_given
            updated = Presenters::HostInventory.rows.find { |entry| entry.id == row.id } || row
            {host: updated.to_json_hash}.to_json
          end
        end

        def save_new_vms : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          on = RequestData.form(context)["on"]? == "1"
          Hotdish::VMs::Intake.set(row.id, on, actor(context))
          message = on ? "#{row.name} accepts new VMs again." : "#{row.name} won't accept new VMs. The ones already on it keep running."
          redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "success", message)
        end

        def save_vm_defaults : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          mode = RequestData.form(context)["cpu_mode"]?.presence
          memory = RequestData.form(context)["return_memory"]? == "true"
          begin
            Hotdish::VMs::HostDefaults.set_cpu_mode(row.id, mode, actor(context)) unless mode == row.cpu_mode
            Hotdish::VMs::HostDefaults.set_return_memory(row.id, memory, actor(context)) unless memory == row.return_memory
          rescue error : Hotdish::VMs::ValidationError
            return redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "error", Presenters::VMPresenter.sentence(error.message))
          end
          redirect_with(context, Presenters::HostPresenter.path(row.id, "settings"), "success", "Saved. New VMs on #{row.name} get these, and VMs already on it keep what they have.")
        end

        def save_s3 : String?
          row = find()
          return redirect_with(context, "/hosts", "error", "That host doesn't exist.") unless row
          return redirect_with(context, "/hosts", "error", "The local host uses the panel's S3 settings, so there's nothing to set here.") if row.local?
          fields = RequestData.form(context)
          change = Hosts::BackupCredentials.save(row.id, fields["s3_access_key"]? || "", fields["s3_secret_key"]? || "", fields["s3_prefix"]? || "", fields.has_key?("clear"), actor(context))
          message = case change
                    in .cleared? then "#{row.name} uses the panel's S3 key again."
                    in .prefix?  then "Saved the S3 prefix for #{row.name} and sent it to the host."
                    in .keys?    then "Saved the S3 key for #{row.name} and sent it to the host."
                    end
          redirect_with(context, back_path(row), "success", message)
        rescue error : Hosts::BackupCredentials::Invalid
          redirect_with(context, row ? back_path(row) : "/hosts", "error", error.message || "Enter both the access key and the secret key.")
        end
      end
    end
  end
end
