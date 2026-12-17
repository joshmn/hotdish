module Hotdish
  module CLI
    module Commands
      class VmCreate
        def initialize(@options : Args::VMCreate)
        end

        def call : Int32
          return MediaCommands.vm_create_iso(@options) if @options.iso
          body = {
            "name"      => JSON::Any.new(@options.name),
            "baseline"  => JSON::Any.new(@options.baseline),
            "protected" => JSON::Any.new(@options.protected),
          }
          @options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
          @options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
          @options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
          @options.address.try { |value| body["address"] = JSON::Any.new(value) }
          @options.address6.try { |value| body["address6"] = JSON::Any.new(value) }
          @options.ip_version.try { |value| body["ip_version"] = JSON::Any.new(value) }
          @options.extra_ipv4.try { |value| body["extra_ipv4"] = JSON::Any.new(value.to_i64) }
          @options.extra_ipv6.try { |value| body["extra_ipv6"] = JSON::Any.new(value.to_i64) }
          body["extra_addresses"] = JSON::Any.new(@options.extra_addresses.map { |value| JSON::Any.new(value) }) unless @options.extra_addresses.empty?
          @options.image.try { |value| body["image"] = JSON::Any.new(value) }
          @options.os.try { |value| body["os"] = JSON::Any.new(value) }
          body["scripts"] = JSON::Any.new(@options.scripts.map { |value| JSON::Any.new(value) }) unless @options.scripts.empty?
          @options.ssh_keys.try { |names| body["ssh_keys"] = JSON::Any.new(names.map { |value| JSON::Any.new(value) }) }
          body["firewalls"] = JSON::Any.new(@options.firewalls.map { |value| JSON::Any.new(value) }) unless @options.firewalls.empty?
          body["private_networks"] = JSON::Any.new(@options.private_networks.map { |value| JSON::Any.new(value) }) unless @options.private_networks.empty?
          @options.host.try { |value| body["host"] = JSON::Any.new(value) }
          @options.password.try { |source| body.merge!(PasswordInput.new.password_body(source)) }
          body["ssh_password"] = JSON::Any.new(true) if @options.ssh_password
          api = ClientCommands.client
          response = api.post("/api/v1/vms", body)
          if generated = response["password"]?.try(&.as_s?)
            if !@options.json
              puts "password for #{@options.name}: #{generated}"
              puts "copy it now, hot dish only shows it once"
            elsif @options.wait
              STDERR.puts "password for #{@options.name}: #{generated}"
            end
          end
          JobOutput.new.job_result(api, response, @options.wait, @options.json, "creating #{@options.name}")
        end
      end
    end
  end
end
