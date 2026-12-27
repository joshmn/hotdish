require "open_api"
require "../../vms/limits"

module Hotdish
  module Web
    module Api
      module Operations
        alias Schema = OpenAPI::Schema

        TEXT    = Schema.new(type: "string")
        INT     = Schema.new(type: "integer")
        NUMBER  = Schema.new(type: "number")
        POINTS  = Schema.new(type: "array", items: Schema.new(type: "array", items: NUMBER, min_items: 2, max_items: 2))
        BOOL    = Schema.new(type: "boolean")
        OBJECT  = Schema.new(type: "object")
        BINARY  = Schema.new(type: "string", format: "binary")
        STRINGS = Schema.new(type: "array", items: TEXT)
        IDS     = Schema.new(type: "array", items: INT)
        OBJECTS = Schema.new(type: "array", items: OBJECT)

        private def self.fields(required : Array(String)? = nil, example : JSON::Any::Type = nil, **properties) : Schema
          Schema.new(type: "object", properties: properties.to_h.transform_keys(&.to_s), required: required, example: example)
        end

        private def self.sample(**values) : JSON::Any::Type
          JSON.parse(values.to_json).raw
        end

        JOB     = fields(job_id: INT)
        OK      = fields(ok: BOOL)
        ERROR   = fields(["error"], error: TEXT, reasons: STRINGS)
        CONFIRM = fields(["confirm_name"], confirm_name: TEXT)

        PATH_EXAMPLES  = {"name" => "web01", "disk" => "data", "snapshot" => "before-upgrade", "integration" => "signoz", "vm" => "web01"}
        QUERY_EXAMPLES = {"metric" => "cpu", "host_id" => 1_i64, "offset" => 0_i64, "q" => "web01", "limit" => 10_i64}

        record Operation, summary : String, status : Int32 = 200, body : Schema? = nil, result : Schema = OBJECT, query : Schema? = nil, accepted : Bool = false, example : JSON::Any::Type = nil do
          def build(id : String, tag : String, head : Bool, names : Array(String), path : String) : OpenAPI::Operation
            parameters = names.map do |name|
              OpenAPI::Parameter.new(name: name, in: "path", required: true, example: path_example(path, name), schema: TEXT)
            end
            if params = query
              params.properties.try &.each do |name, schema|
                parameters << OpenAPI::Parameter.new(name: name, in: "query", required: !!params.required.try(&.includes?(name)), example: QUERY_EXAMPLES[name]?, schema: schema)
              end
            end
            request_body = body.try do |schema|
              media = schema == BINARY ? "application/octet-stream" : "application/json"
              OpenAPI::RequestBody.new(required: schema == BINARY || !schema.required.nil?, content: {media => OpenAPI::MediaType.new(schema: schema, example: example)})
            end
            responses = {
              status.to_s => response(HTTP::Status.new(status).description.to_s, result, head),
              "401"       => response("Authentication required", ERROR, head),
              "default"   => response("Request failed", ERROR, head),
            }
            responses["202"] = response("Accepted", JOB, head) if accepted
            security = [{"reportingKey" => [] of String}] if path == "/api/v1/metrics/push"
            OpenAPI::Operation.new(security: security, operation_id: id, tags: [tag], summary: summary, parameters: parameters.empty? ? nil : parameters, request_body: request_body, responses: responses)
          end

          private def path_example(path : String, name : String) : String
            return "debian-12" if path.starts_with?("/api/v1/os/")
            return "custom-golden" if path.starts_with?("/api/v1/images/custom/")
            PATH_EXAMPLES.fetch(name, "1")
          end

          private def response(description : String, schema : Schema, head : Bool) : OpenAPI::Response
            content = {"application/json" => OpenAPI::MediaType.new(schema: schema)} unless head
            OpenAPI::Response.new(description: description, content: content)
          end
        end

        HEALTH_REPORT   = fields(checked_at: INT, sampled_at: INT, smart_at: INT, status: TEXT, ram_percent: NUMBER, disk_percent: NUMBER, readings: OBJECTS)
        HOST_ROW        = fields(example: sample(id: 1, name: "rack01", connected: true, accepts_new_vms: true, vm_count: 3), id: INT, name: TEXT, connected: BOOL, accepts_new_vms: BOOL, vm_count: INT)
        JOB_ROW         = fields(example: sample(id: 42, kind: "backup", vm_name: "web01", status: "running", percent: 35), id: INT, kind: TEXT, vm_name: TEXT, status: TEXT, percent: INT)
        VM              = fields(example: sample(id: 1, name: "web01", host_id: 1, host: "rack01", os: "debian-12", state: "running", status: "ready", vcpus: 2, ram_mb: 4096, disk_gb: 40, protected: true), id: INT, name: TEXT, host_id: INT, host: TEXT, os: TEXT, state: TEXT, status: TEXT, vcpus: INT, ram_mb: INT, disk_gb: INT, protected: BOOL, notes: TEXT)
        VM_RESULT       = fields(ok: BOOL, vm: VM)
        CREATE_VM       = fields(["name"], name: TEXT, host_id: INT, host: TEXT, os: TEXT, image_id: INT, vcpus: INT, ram_mb: INT, disk_gb: INT, address: TEXT, ip_version: TEXT, address6: TEXT, extra_ipv4: INT, extra_ipv6: INT, extra_addresses: STRINGS, ssh_key_ids: IDS, script_ids: IDS, baseline: BOOL, protected: BOOL, private_network_ids: IDS, firewall_ids: IDS, password: TEXT, password_hash: TEXT, generate_password: BOOL, ssh_password: BOOL)
        DISK            = fields(disk: OBJECT, message: TEXT)
        IP              = fields(address: TEXT, family: INT)
        HOST            = fields(host_id: INT, host: TEXT)
        SUBNET          = fields(["cidr"], host_id: INT, host: TEXT, cidr: TEXT, gateway: TEXT, dns: STRINGS, excluded: STRINGS, vlan: INT, mode: TEXT)
        SNAPSHOT_POLICY = fields(frequency: TEXT, hour: INT, minute: INT, weekday: INT, running_only: BOOL, keep: INT, max_age_days: INT, max_gb: INT)
        SCHEDULE        = fields(schedule: OBJECT)
        DEFAULTS        = fields(defaults: OBJECT)
        ISO_JOB         = fields(job_id: INT, iso: OBJECT)
        IMAGE_JOB       = fields(job_id: INT, image: TEXT, file: TEXT)
        SYSTEM          = fields(system: OBJECT)
        NETWORKS        = fields(private_networks: OBJECTS)
        FIREWALL        = fields(firewall: OBJECT)
        SCRIPT          = fields(script: OBJECT)
        LIMITS          = Schema.new(type: "object", properties: Hotdish::VMs::Limits::FIELDS.to_h { |field| {field.key, INT} }.merge({"none" => BOOL}))

        ALL = {
          "VMs.api_index"                       => Operation.new("List VMs", result: fields(vms: Schema.new(type: "array", items: VM))),
          "VMs.api_show"                        => Operation.new("Get a VM", result: fields(vm: VM)),
          "VMs.api_create"                      => Operation.new("Create a VM", 201, body: CREATE_VM, result: fields(example: sample(job_id: 42, vm: {id: 1, name: "web01", state: "provisioning", status: "provisioning"}), job_id: INT, vm: VM, password: TEXT), example: sample(name: "web01", vcpus: 2, ram_mb: 4096, disk_gb: 40)),
          "VMs.api_bulk"                        => Operation.new("Snapshot, back up or reboot multiple VMs", body: fields(%w[action vm_names], action: TEXT, vm_names: STRINGS), result: fields(action: TEXT, ok: INT, failed: INT, results: OBJECTS), example: sample(action: "backup", vm_names: ["web01", "web02"])),
          "VMs.api_events"                      => Operation.new("List VM events", query: fields(from: INT, to: INT), result: fields(events: OBJECTS)),
          "VMs.api_os"                          => Operation.new("List available operating systems", result: fields(os: OBJECTS)),
          "VMs.api_placement"                   => Operation.new("Find hosts that fit a VM", query: fields(os: TEXT, vcpus: INT, ram_mb: INT, disk_gb: INT, ip_version: TEXT, extra_ipv4: INT, extra_ipv6: INT), result: fields(hosts: OBJECTS)),
          "VMPower.api_start"                   => Operation.new("Start a VM", result: VM_RESULT),
          "VMPower.api_stop"                    => Operation.new("Shut down a VM", result: VM_RESULT),
          "VMPower.api_force_off"               => Operation.new("Force a VM off", result: VM_RESULT),
          "VMPower.api_reboot"                  => Operation.new("Reboot a VM", result: VM_RESULT),
          "VMPower.api_restart"                 => Operation.new("Restart a VM now or schedule a restart", body: fields(at: TEXT), result: fields(ok: BOOL, job_id: INT, restart: OBJECT), example: sample()),
          "VMPower.api_restart_cancel"          => Operation.new("Cancel a scheduled restart", result: OK),
          "VMConfiguration.api_config"          => Operation.new("Get saved and running VM settings", result: fields(config: OBJECT, pending: OBJECT, dns: OBJECT, placement: OBJECT)),
          "VMConfiguration.api_change_config"   => Operation.new("Change VM settings", body: fields(cpu_mode: TEXT, watchdog: BOOL, autostart: BOOL, return_memory: BOOL, numa_node: TEXT, numa_strict: BOOL), result: fields(ok: BOOL, config: OBJECT, placement: OBJECT), example: sample(autostart: true)),
          "VMConfiguration.api_resize"          => Operation.new("Resize a VM", body: fields(vcpus: INT, ram_mb: INT, disk_gb: INT, restart: BOOL), result: fields(ok: BOOL, job_id: INT, vm: VM), example: sample(vcpus: 4, ram_mb: 8192)),
          "VMConfiguration.api_limits"          => Operation.new("Get VM speed limits", result: fields(limits: OBJECT)),
          "VMConfiguration.api_set_limits"      => Operation.new("Change VM speed limits", body: LIMITS, result: fields(ok: BOOL, limits: OBJECT), example: sample(disk_read_mbps: 100)),
          "VMConfiguration.api_features"        => Operation.new("Get VM features", result: fields(features: OBJECT)),
          "VMConfiguration.api_enable_features" => Operation.new("Enable missing VM features", result: fields(ok: BOOL, features: OBJECT, restart_needed: BOOL)),
          "VMManagement.api_delete_preview"     => Operation.new("Preview what deleting a VM will remove", result: fields(name: TEXT, host: TEXT, disks: OBJECTS, addresses: STRINGS, backups: OBJECT)),
          "VMManagement.api_delete"             => Operation.new("Delete a VM", body: CONFIRM, result: JOB, example: sample(confirm_name: "web01")),
          "VMManagement.api_cleanup"            => Operation.new("Clean up a failed VM creation", body: CONFIRM, result: JOB, example: sample(confirm_name: "web01")),
          "VMManagement.api_reinstall"          => Operation.new("Reinstall a VM", 202, body: fields(["confirm_name"], confirm_name: TEXT, os: TEXT, image_id: INT, baseline: BOOL, script_ids: IDS, ssh_key_ids: IDS, delete_disks: BOOL), result: JOB, example: sample(confirm_name: "web01", os: "debian-12")),
          "VMManagement.api_protect"            => Operation.new("Set deletion protection", body: fields(protected: BOOL, confirm_name: TEXT), result: VM_RESULT, example: sample(protected: true)),
          "VMManagement.api_notes"              => Operation.new("Set VM notes", body: fields(notes: TEXT), result: VM_RESULT, example: sample(notes: "Staging web server")),
          "VMMoves.api_move_destinations"       => Operation.new("List destination hosts", result: fields(destinations: OBJECTS)),
          "VMMoves.api_check_move"              => Operation.new("Preview a VM move", query: fields(host_id: INT, host: TEXT, address: TEXT, probe: BOOL), result: fields(plan: OBJECT)),
          "VMMoves.api_move"                    => Operation.new("Move a VM to another host", 202, body: fields(["confirm_name"], confirm_name: TEXT, host_id: INT, host: TEXT, address: TEXT, force_off: BOOL, network_by_hand: BOOL), result: JOB, example: sample(confirm_name: "web01", host_id: 2)),
          "VMNetworking.api_dns"                => Operation.new("Set VM DNS servers", body: fields(dns: STRINGS), result: JOB, example: sample(dns: ["1.1.1.1", "1.0.0.1"])),
          "VMNetworking.api_change_ip"          => Operation.new("Change the primary IP address", body: IP, result: JOB, example: sample(address: "auto")),
          "VMNetworking.api_add_ip"             => Operation.new("Add an IP address", 202, body: IP, result: JOB, example: sample(address: "auto", family: 4)),
          "VMNetworking.api_remove_ip"          => Operation.new("Remove an IP address", 202, body: fields(["address"], address: TEXT), result: JOB, example: sample(address: "192.0.2.10")),
          "VMNetworking.api_firewalls"          => Operation.new("Get VM firewall assignments and rules", result: fields(firewalls: OBJECTS, status: TEXT)),
          "VMNetworking.api_assign_firewalls"   => Operation.new("Replace VM firewall assignments", 202, body: fields(firewall_ids: IDS), result: JOB, example: sample(firewall_ids: [3])),
          "VMGuest.api_exec"                    => Operation.new("Run a command in the guest", body: fields(["command"], command: TEXT), result: fields(exit_code: INT, stdout: TEXT, stderr: TEXT, timed_out: BOOL), example: sample(command: "uptime")),
          "VMGuest.api_integrations"            => Operation.new("List guest integrations", result: fields(integrations: OBJECTS)),
          "VMGuest.api_install_integration"     => Operation.new("Install or update a guest integration", 202, result: JOB),
          "VMGuest.api_remove_integration"      => Operation.new("Remove a guest integration", 202, result: JOB),
          "VMGuest.api_run_scripts"             => Operation.new("Run saved scripts", 202, body: fields(script_ids: IDS), result: JOB, example: sample(script_ids: [2])),
          "VMAccess.api_reset_password"         => Operation.new("Reset the VM user password", body: fields(password: TEXT, password_hash: TEXT, generate_password: BOOL), result: fields(ok: BOOL, password: TEXT), example: sample(generate_password: true)),
          "VMAccess.api_remove_password"        => Operation.new("Disable password login", result: OK),
          "VMAccess.api_push_ssh_key"           => Operation.new("Add a saved SSH key to a VM", result: OK),
          "VMAccess.api_revoke_ssh_key"         => Operation.new("Revoke an SSH key on a VM", result: OK),
          "Terminal.vnc_status"                 => Operation.new("Check whether VNC is available", result: OK),
          "Rescue.api_show"                     => Operation.new("Get rescue status", result: fields(rescue: OBJECT)),
          "Rescue.api_create"                   => Operation.new("Enter rescue mode", 202, body: fields(stop: BOOL), result: JOB, example: sample(stop: true)),
          "Rescue.api_boot"                     => Operation.new("Boot the rescue system again", 202, result: JOB),
          "Rescue.api_leave"                    => Operation.new("Leave rescue mode", 202, result: JOB),
          "Disks.api_index"                     => Operation.new("List extra disks", result: fields(disks: OBJECTS)),
          "Disks.api_create"                    => Operation.new("Add a disk", 201, body: fields(name: TEXT, size_gb: INT), result: DISK, example: sample(name: "data", size_gb: 20)),
          "Disks.api_grow"                      => Operation.new("Grow a disk", body: fields(size_gb: INT), result: DISK, example: sample(size_gb: 40)),
          "Disks.api_format"                    => Operation.new("Format and mount a disk", result: DISK),
          "Disks.api_remove"                    => Operation.new("Remove a disk and its data", body: CONFIRM, result: OK, example: sample(confirm_name: "data")),
          "Backups.api_index"                   => Operation.new("List VM backups", result: fields(backups: OBJECTS, schedule: OBJECT)),
          "Backups.api_create"                  => Operation.new("Back up a VM now", 202, result: JOB),
          "Backups.api_schedule"                => Operation.new("Get a backup schedule", result: SCHEDULE),
          "Backups.api_update_schedule"         => Operation.new("Update a backup schedule", body: fields(frequency: TEXT, hour: INT, weekday: INT, keep_daily: INT, keep_weekly: INT, keep_monthly: INT, max_age_days: INT, max_size_gb: INT, full_every_days: INT, copy_method: TEXT, drill_interval_days: INT), result: SCHEDULE, example: sample(frequency: "daily", hour: 2)),
          "Backups.api_restore_estimate"        => Operation.new("Estimate restore time", query: fields(host: TEXT), result: fields(bytes: INT, host_id: INT, text: TEXT, measured: BOOL)),
          "Backups.api_restore"                 => Operation.new("Restore a backup in place or to a new VM", 202, body: fields(["mode"], mode: TEXT, confirm: TEXT, as: TEXT, host: TEXT, address: TEXT), result: JOB, example: sample(mode: "new", as: "web02")),
          "Snapshots.api_index"                 => Operation.new("List VM snapshots", result: fields(snapshots: OBJECTS)),
          "Snapshots.api_create"                => Operation.new("Take a snapshot", 201, body: fields(description: TEXT), result: fields(snapshot: OBJECT, job_id: INT), accepted: true, example: sample(description: "Before upgrade")),
          "Snapshots.api_revert"                => Operation.new("Revert to a snapshot", 202, body: CONFIRM, result: JOB, example: sample(confirm_name: "web01")),
          "Snapshots.api_delete"                => Operation.new("Delete a snapshot", 202, result: JOB),
          "Snapshots.api_schedule"              => Operation.new("Get a VM snapshot schedule", result: SCHEDULE),
          "Snapshots.api_save_schedule"         => Operation.new("Set snapshot schedule overrides", body: SNAPSHOT_POLICY, result: SCHEDULE, example: sample(frequency: "daily", hour: 2, keep: 5)),
          "Snapshots.api_reset_schedule"        => Operation.new("Reset the snapshot schedule to defaults", result: SCHEDULE),
          "Defaults.api_snapshots"              => Operation.new("Get snapshot defaults", result: DEFAULTS),
          "Defaults.api_update_snapshots"       => Operation.new("Update snapshot defaults", body: SNAPSHOT_POLICY, result: DEFAULTS, example: sample(keep: 5)),
          "Defaults.api_replace_snapshots"      => Operation.new("Set snapshot defaults", body: SNAPSHOT_POLICY, result: DEFAULTS, example: sample(frequency: "daily", hour: 2, keep: 5)),
          "Hosts.api_health"                    => Operation.new("Assess current host health", result: HEALTH_REPORT),
          "Hosts.api_health_check"              => Operation.new("Run and save a host health check", result: HEALTH_REPORT),
          "Hosts.api_index"                     => Operation.new("List hosts", result: fields(hosts: Schema.new(type: "array", items: HOST_ROW))),
          "HostSettings.api_update"             => Operation.new("Change host settings", body: fields(accepts_new_vms: BOOL, return_memory: BOOL, cpu_mode: TEXT), result: fields(host: OBJECT), example: sample(accepts_new_vms: true)),
          "HostEnrollment.api_join"             => Operation.new("Create a host join command", 201, body: fields(name: TEXT, tailscale: BOOL, create_bridge: BOOL), result: fields(id: INT, command: TEXT, address: TEXT, agent_url: TEXT, expires_at: INT), example: sample(name: "rack02", tailscale: true)),
          "HostNetworking.api_add_ips"          => Operation.new("Add addresses to a host", 201, body: fields(addresses: TEXT, gateway: TEXT, dns: STRINGS, vlan: INT), result: fields(subnet_id: INT, added: INT), example: sample(addresses: "192.0.2.10/24", gateway: "192.0.2.1", dns: ["1.1.1.1"])),
          "HostNetworking.api_remove_ip"        => Operation.new("Remove a host address", result: OK),
          "BringIn.api_survey"                  => Operation.new("Inspect VMs available for import", result: fields(host_id: INT, pools: OBJECTS, candidates: OBJECTS)),
          "BringIn.api_start"                   => Operation.new("Import existing VMs", 202, body: fields(["vms"], vms: STRINGS, at: TEXT), result: JOB, example: sample(vms: ["web01"])),
          "BringIn.api_ignore"                  => Operation.new("Ignore an unmanaged VM", body: fields(["name"], name: TEXT), result: OK, example: sample(name: "web01")),
          "BringIn.api_unignore"                => Operation.new("Stop ignoring an unmanaged VM", body: fields(["uuid"], uuid: TEXT), result: OK, example: sample(uuid: "12345678-1234-4321-8654-123456789abc")),
          "Drift.api_index"                     => Operation.new("List host drift reports", result: fields(hosts: OBJECTS)),
          "Drift.api_adopt"                     => Operation.new("Adopt an unmanaged domain", 201, body: fields(["name"], name: TEXT, host_id: INT, host: TEXT), result: fields(vm: OBJECT), example: sample(name: "web01", host_id: 1)),
          "Drift.api_refresh"                   => Operation.new("Check a host for drift", body: HOST, result: JOB, example: sample(host_id: 1)),
          "Images.api_index"                    => Operation.new("List system and custom images", result: fields(default: TEXT, systems: OBJECTS, custom: OBJECTS)),
          "Images.api_enable"                   => Operation.new("Enable an operating system", result: SYSTEM),
          "Images.api_disable"                  => Operation.new("Disable an operating system", result: SYSTEM),
          "Images.api_default"                  => Operation.new("Set the default operating system", result: SYSTEM),
          "Images.api_host_images"              => Operation.new("List images on a host", result: fields(host: TEXT, arch: TEXT, images: OBJECTS)),
          "Images.api_download"                 => Operation.new("Download an image to a host", 202, body: fields(["os"], os: TEXT), result: IMAGE_JOB, example: sample(os: "debian-12")),
          "Images.api_refresh"                  => Operation.new("Refresh an image on a host", 202, body: fields(["os"], os: TEXT), result: IMAGE_JOB, example: sample(os: "debian-12")),
          "Images.api_delete"                   => Operation.new("Delete an image file from a host", body: fields(["file"], file: TEXT), result: OK, example: sample(file: "debian-12.qcow2")),
          "Images.api_add_custom"               => Operation.new("Add a custom image", 201, body: fields(name: TEXT, url: TEXT, checksum: TEXT, arch: TEXT, behaves_like: TEXT), result: fields(image: OBJECT), example: sample(name: "golden", url: "https://example.com/golden.qcow2", checksum: "REPLACE_WITH_SHA256", arch: "amd64", behaves_like: "debian")),
          "Images.api_edit_custom"              => Operation.new("Update a custom image", body: fields(name: TEXT, url: TEXT, checksum: TEXT), result: fields(image: OBJECT), example: sample(name: "golden-v2")),
          "Images.api_delete_custom"            => Operation.new("Delete a custom image", result: OK),
          "Isos.api_index"                      => Operation.new("List ready ISOs", result: fields(isos: OBJECTS)),
          "Isos.api_host_isos"                  => Operation.new("List ISOs on a host", result: fields(host: TEXT, folder: TEXT, isos: OBJECTS)),
          "Isos.api_add_url"                    => Operation.new("Download an ISO", 202, body: fields(["url"], url: TEXT, name: TEXT, checksum: TEXT), result: ISO_JOB, example: sample(url: "https://example.com/installer.iso")),
          "Isos.api_add_virtio"                 => Operation.new("Download the VirtIO drivers ISO", 202, result: ISO_JOB),
          "Isos.api_begin_upload"               => Operation.new("Start or resume an ISO upload", 201, body: fields(%w[name size_bytes], name: TEXT, size_bytes: INT), result: fields(iso: OBJECT, offset: INT, chunk_bytes: INT), example: sample(name: "installer.iso", size_bytes: 104857600)),
          "Isos.api_upload_chunk"               => Operation.new("Upload the next ISO chunk", query: fields(["offset"], offset: INT), body: BINARY, result: fields(offset: INT)),
          "Isos.api_finish_upload"              => Operation.new("Finish an ISO upload", body: fields(sha256: TEXT), result: fields(iso: OBJECT), example: sample()),
          "Isos.api_cancel_upload"              => Operation.new("Cancel an ISO upload", result: OK),
          "Isos.api_delete"                     => Operation.new("Delete an ISO", result: OK),
          "Isos.api_save_folder"                => Operation.new("Set the host ISO folder", body: fields(folder: TEXT), result: fields(folder: TEXT), example: sample(folder: "/var/lib/libvirt/isos")),
          "Isos.api_create"                     => Operation.new("Create a VM from an ISO", 201, body: fields(["name"], name: TEXT, iso_id: INT, iso: TEXT, drivers_iso_id: INT, vcpus: INT, ram_mb: INT, disk_gb: INT, system: TEXT, address: TEXT, firmware: TEXT, tpm: BOOL, protected: BOOL, firewall_ids: IDS), result: fields(job_id: INT, vm: VM), example: sample(name: "web01", iso_id: 1)),
          "Isos.api_eject"                      => Operation.new("Eject an ISO and boot from disk", result: fields(vm: VM)),
          "Network.api_show_ips"                => Operation.new("List IP addresses", query: fields(host_id: INT), result: fields(ips: OBJECTS, free_count: INT)),
          "Network.api_add_subnet"              => Operation.new("Add a subnet", 201, body: SUBNET, result: fields(subnet_id: INT), example: sample(host_id: 1, cidr: "192.0.2.0/24", gateway: "192.0.2.1", dns: ["1.1.1.1"])),
          "Network.api_add_ipv6"                => Operation.new("Add an IPv6 block", 201, body: SUBNET, result: fields(subnet_id: INT), example: sample(host_id: 1, cidr: "2001:db8::/64", mode: "routed", gateway: "2001:db8::1", dns: ["2606:4700:4700::1111"])),
          "Network.api_remove_subnet"           => Operation.new("Remove a subnet", result: OK),
          "PrivateNetworks.api_index"           => Operation.new("List private networks", result: NETWORKS),
          "PrivateNetworks.api_show"            => Operation.new("Get a private network", result: fields(private_network: OBJECT)),
          "PrivateNetworks.api_create"          => Operation.new("Create a private network", 201, body: fields(%w[host_id name], host_id: INT, name: TEXT), result: fields(private_network: OBJECT), example: sample(host_id: 1, name: "staging")),
          "PrivateNetworks.api_add_members"     => Operation.new("Add VMs to a private network", 202, body: fields(["vm_ids"], vm_ids: IDS), result: fields(jobs: OBJECTS, errors: OBJECTS), example: sample(vm_ids: [3, 4])),
          "PrivateNetworks.api_remove_member"   => Operation.new("Detach a VM from a private network", result: JOB),
          "PrivateNetworks.api_delete"          => Operation.new("Delete a private network", body: CONFIRM, result: JOB, example: sample(confirm_name: "staging")),
          "PrivateNetworks.api_vm_memberships"  => Operation.new("List networks joined by a VM", result: NETWORKS),
          "PrivateNetworks.api_vm_join"         => Operation.new("Join a private network", 202, body: fields(["network_id"], network_id: INT), result: JOB, example: sample(network_id: 1)),
          "PrivateNetworks.api_vm_leave"        => Operation.new("Leave a private network", 202, result: JOB),
          "Firewalls.api_index"                 => Operation.new("List firewalls and rules", result: fields(firewalls: OBJECTS)),
          "Firewalls.api_show"                  => Operation.new("Get a firewall", result: FIREWALL),
          "Firewalls.api_create"                => Operation.new("Create a firewall", 201, body: fields(["name"], name: TEXT, rules: OBJECTS), result: FIREWALL, example: sample(name: "web", rules: [{protocol: "tcp", ports: "443", source: "any"}])),
          "Firewalls.api_update"                => Operation.new("Change a firewall", body: fields(name: TEXT, rules: OBJECTS), result: fields(firewall: OBJECT, job_ids: IDS), example: sample(name: "web-https")),
          "Firewalls.api_delete"                => Operation.new("Delete a firewall", result: OK),
          "Scripts.api_index"                   => Operation.new("List startup scripts", result: fields(scripts: OBJECTS)),
          "Scripts.api_create"                  => Operation.new("Create a startup script", 201, body: fields(%w[name body], name: TEXT, body: TEXT), result: SCRIPT, example: sample(name: "check", body: "uptime")),
          "Scripts.api_update"                  => Operation.new("Update a startup script", body: fields(name: TEXT, body: TEXT), result: SCRIPT, example: sample(body: "uname -a")),
          "Scripts.api_delete"                  => Operation.new("Delete a startup script", result: OK),
          "SSHKeys.api_index"                   => Operation.new("List saved SSH keys", result: fields(ssh_keys: OBJECTS)),
          "SSHKeys.api_create"                  => Operation.new("Add an SSH key", 201, body: fields(%w[name public_key], name: TEXT, public_key: TEXT), result: fields(ssh_key: OBJECT), example: sample(name: "laptop", public_key: "ssh-ed25519 REPLACE_WITH_PUBLIC_KEY")),
          "Jobs.api_list"                       => Operation.new("List recent jobs", query: fields(limit: INT, status: TEXT, kind: TEXT, host: TEXT, vm: TEXT, subject_type: TEXT, subject_id: INT), result: fields(jobs: Schema.new(type: "array", items: JOB_ROW))),
          "Jobs.api_show"                       => Operation.new("Get a job", result: fields(job: JOB_ROW)),
          "Jobs.api_log"                        => Operation.new("Read a job log", result: fields(example: sample(job_id: 42, status: "running", log: "Backing up web01"), job_id: INT, status: TEXT, log: TEXT, lines: OBJECTS)),
          "Jobs.api_cancel"                     => Operation.new("Cancel a job", result: fields(cancelled: BOOL, job_id: INT)),
          "Monitoring.api_alerts"               => Operation.new("List alerts", query: fields(status: TEXT, limit: INT, offset: INT), result: fields(alerts: OBJECTS)),
          "Monitoring.api_acknowledge"          => Operation.new("Acknowledge an alert", result: fields(ok: BOOL, alert: OBJECT)),
          "Monitoring.host_stats"               => Operation.new("Get the latest host statistics", result: fields(ts: INT, cpu_percent: NUMBER, cpu_count: INT, memory_total_kb: INT, memory_used_kb: INT, load1: NUMBER, load5: NUMBER, load15: NUMBER, uptime_seconds: INT, disks: OBJECTS, disk_read_bps: INT, disk_write_bps: INT, network: OBJECTS, temperatures: OBJECTS, raid: OBJECTS, libvirtd_up: BOOL, swap_total_kb: INT, swap_free_kb: INT, hardware_corrupted_kb: INT)),
          "Monitoring.push_metrics"             => Operation.new("Report custom metrics using a machine reporting key", status: 202, body: fields(at: INT, readings: OBJECTS), result: fields(message: TEXT), example: sample(readings: [{metric: "queue_depth", value: 12}])),
          "Monitoring.metrics"                  => Operation.new("Get monitoring data", query: fields(["metric"], metric: TEXT, subject: TEXT, host_id: INT, range: TEXT, from: INT, to: INT), result: fields(example: sample(points: [[1700000000, 12.5], [1700000060, 16.1]], step: 60, from: 1700000000, to: 1700000120), points: POINTS, step: INT, source: TEXT, from: INT, to: INT)),
          "Audit.api_list"                      => Operation.new("List audit entries", query: fields(since: TEXT, limit: INT, actor: TEXT, action: TEXT, target: TEXT, ip: TEXT, from: TEXT, to: TEXT), result: fields(entries: OBJECTS)),
          "Search.index"                        => Operation.new("Search the panel", query: fields(q: TEXT), result: fields(query: TEXT, groups: OBJECTS)),
        }
      end
    end
  end
end
