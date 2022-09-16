require "kemal"
require "./integrations"

module Hotdish
  module Web
    module Routes
      module Defaults
        extend Helpers

        def self.groups : Array(SettingsForm::Card)
          images = Hotdish.db.reader.query_all("SELECT name FROM images WHERE enabled = 1 ORDER BY name", as: String)
          configured = Settings.string("vm.image")
          images << configured unless configured.empty? || images.includes?(configured)
          image_options = images.map { |name| SettingsForm::Option.new(name, name) }
          [
            SettingsForm::Card.new("vm", "New VM defaults", "Pre-filled on the new VM form.", [
              SettingsForm::Field.new("vm.username", "Username", "text", rule: "username"),
              SettingsForm::Field.new("vm.image", "Base image", "select", options: image_options),
              SettingsForm::Field.new("vm.vcpus", "vCPUs", "int", min: 1, max: 256),
              SettingsForm::Field.new("vm.ram_mb", "RAM (MB)", "int", min: 256, max: 4_194_304),
              SettingsForm::Field.new("vm.disk_gb", "Disk (GB)", "int", min: 1, max: 65536),
              SettingsForm::Field.new("vm.dns", "DNS servers", "text", help: "IP addresses, separated by commas.", rule: "dns"),
              SettingsForm::Field.new("vm.baseline_default", "Apply the guest baseline to new VMs", "bool"),
            ]),
            SettingsForm::Card.new("capacity", "Capacity", "Creating or resizing a VM is refused when it would break these limits.", [
              SettingsForm::Field.new("capacity.disk_overcommit", "Disk overcommit ratio", "float", help: "Virtual disk size allowed per byte of real space. qcow2 is sparse, so above 1 is normal.", min: 1, max: 10),
              SettingsForm::Field.new("capacity.disk_min_free_percent", "Minimum free disk (%)", "int", help: "Real free space has to stay above this after the change.", min: 1, max: 90),
              SettingsForm::Field.new("capacity.ram_reserve_mb", "RAM reserved for the host (MB)", "int", min: 0, max: 1_048_576),
              SettingsForm::Field.new("capacity.ram_overcommit", "RAM overcommit ratio", "float", min: 0.5, max: 4),
              SettingsForm::Field.new("capacity.vcpu_ratio", "vCPU to core ratio", "float", min: 1, max: 32),
            ]),
            SettingsForm::Card.new("retention", "Retention", "How long records are kept.", [
              SettingsForm::Field.new("audit.retention_days", "Audit log (days)", "int", help: "Entries newer than this can't be deleted. Minimum 30.", min: 30, max: 3650),
              SettingsForm::Field.new("terminal.recording_retention_days", "Terminal recordings (days)", "int", min: 1, max: 3650),
              SettingsForm::Field.new("terminal.idle_minutes", "Close idle terminals after (minutes)", "int", min: 1, max: 1440),
            ]),
          ]
        end

        def self.fields : Array(SettingsForm::Field)
          groups.flat_map(&.fields)
        end

        def self.draw : Nil
          get "/system/defaults" do |env|
            page(env)
          end

          post "/system/defaults" do |env|
            save(env)
          end
        end

        def self.page(env : HTTP::Server::Context, errors : Array(String) = [] of String, submitted : Hash(String, String) = {} of String => String) : String
          title = "Defaults"
          nav = "defaults"
          cards = groups
          values = {} of String => String
          cards.each { |card| values.merge!(SettingsForm.current_values(card.fields)) }
          values.merge!(submitted)
          secret_state = {} of String => Bool
          render "src/views/system/defaults.ecr", "src/views/layout.ecr"
        end

        def self.save(env : HTTP::Server::Context) : String?
          all = fields
          params = SettingsForm.params_hash(env.params.body)
          result = SettingsForm.apply(all, params, actor(env), "defaults", record_values: true)
          unless result.ok?
            env.response.status_code = 422
            return page(env, result.errors, SettingsForm.submitted_values(all, params))
          end
          redirect_with(env, "/system/defaults", "success", result.changes.empty? ? "Nothing changed." : "Saved defaults.")
        end
      end
    end
  end
end
