require "digest/sha256"
require "uri"
require "./args"
require "./client_commands"
require "./rows"
require "./table"
require "./prompt"

module Hotdish
  module CLI
    module MediaCommands
      ISO_USAGE = "usage: hotdish iso list|add|virtio|upload|delete"

      def self.os(rest : Array(String)) : Int32
        raise UsageError.new("usage: hotdish os list [--json]") unless rest.first? == "list"
        json = false
        banner = "os list [--json]"
        parsed = Args.scan(rest[1..], banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        Args.exactly(parsed, 0, banner)
        ClientCommands.show(ClientCommands.client.get("/api/v1/os"), json) { |body| systems(body) }
      end

      def self.systems(json : JSON::Any) : String
        rows = Rows.list(json, "os").map do |entry|
          arches = Rows.field(entry, "arches").try(&.as_a?).try(&.map(&.as_s).join(" ")) || "-"
          default = Rows.field(entry, "default").try(&.as_bool?) ? "yes" : ""
          [Rows.cell(entry, "id"), Rows.cell(entry, "label"), Rows.cell(entry, "username"), arches, default]
        end
        Table.render(["id", "system", "user", "arches", "default"], rows)
      end

      def self.iso(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"   then iso_list(args)
        when "add"    then iso_add(args)
        when "virtio" then iso_virtio(args)
        when "upload" then iso_upload(args)
        when "delete" then iso_delete(args)
        else
          raise UsageError.new(ISO_USAGE)
        end
      end

      def self.isos(json : JSON::Any) : String
        rows = Rows.list(json, "isos").map do |entry|
          size = Rows.number(entry, "size_bytes").try { |bytes| "#{(bytes / (1024.0 * 1024 * 1024)).round(2)} GB" } || "-"
          used = Rows.field(entry, "used_by").try(&.as_a?).try(&.map(&.as_s).join(" ")).presence || "-"
          [Rows.cell(entry, "id"), Rows.cell(entry, "name"), size, Rows.cell(entry, "status"), Rows.cell(entry, "source"), used]
        end
        Table.render(["id", "name", "size", "status", "source", "in use by"], rows)
      end

      def self.iso_list(argv : Array(String)) : Int32
        host = nil
        json = false
        banner = "iso list [--host name] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "only this host, and look in its ISO folder too") { |value| host = value }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        Args.exactly(parsed, 0, banner)
        api = ClientCommands.client
        response = host ? api.get("/api/v1/hosts/#{URI.encode_path_segment(host.not_nil!)}/isos") : api.get("/api/v1/isos")
        ClientCommands.show(response, json) { |body| isos(body) }
      end

      def self.iso_add(argv : Array(String)) : Int32
        host = nil
        name = nil
        checksum = nil
        wait = false
        json = false
        banner = "iso add <https-url> --host name [--name file.iso] [--checksum sha256] [--wait] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "host that downloads the ISO and keeps it") { |value| host = value }
          parser.on("--name FILE", "file name to save it under, ending in .iso") { |value| name = value }
          parser.on("--checksum HEX", "sha256 or sha512 checksum from the download page") { |value| checksum = value }
          parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        url = Args.exactly(parsed, 1, banner).first
        target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
        body = {"url" => url}
        name.try { |value| body["name"] = value }
        checksum.try { |value| body["checksum"] = value }
        api = ClientCommands.client
        ClientCommands.job_result(api, api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos", body), wait, json, "downloading #{name || File.basename(URI.parse(url).path)}")
      end

      def self.iso_virtio(argv : Array(String)) : Int32
        host = nil
        wait = false
        json = false
        banner = "iso virtio --host name [--wait] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "host that downloads the ISO and keeps it") { |value| host = value }
          parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        Args.exactly(parsed, 0, banner)
        target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
        api = ClientCommands.client
        ClientCommands.job_result(api, api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos/virtio", {} of String => String), wait, json, "downloading virtio-win.iso")
      end

      def self.iso_upload(argv : Array(String)) : Int32
        host = nil
        name = nil
        checksum = nil
        json = false
        banner = "iso upload <file> --host name [--name file.iso] [--sha256 hex] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "host that keeps the ISO") { |value| host = value }
          parser.on("--name FILE", "file name to save it under, ending in .iso") { |value| name = value }
          parser.on("--sha256 HEX", "sha256 to check the file against once it's uploaded") { |value| checksum = value }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        path = Args.exactly(parsed, 1, banner).first
        target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
        raise Failure.new("#{path} isn't a file") unless File.file?(path)
        size = File.size(path).to_i64
        api = ClientCommands.client
        begun = api.post("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos/uploads", {"name" => name || File.basename(path), "size_bytes" => size})
        iso_id = begun["iso"]["id"].as_i64
        chunk = begun["chunk_bytes"]?.try(&.as_i?) || 4 * 1024 * 1024
        offset = begun["offset"]?.try(&.as_i64?) || 0_i64
        STDERR.puts "resuming at #{offset // (1024 * 1024)} MB" if offset > 0
        buffer = Bytes.new(chunk)
        last_report = Time.instant
        File.open(path) do |file|
          file.seek(offset)
          while offset < size
            count = file.read(buffer)
            raise Failure.new("#{path} got shorter in the middle of the upload") if count == 0
            answer = upload_piece(api, iso_id, offset, buffer[0, count])
            offset = answer
            file.seek(offset)
            if Time.instant - last_report >= 2.seconds || offset >= size
              last_report = Time.instant
              STDERR.puts "sent #{offset // (1024 * 1024)} of #{size // (1024 * 1024)} MB"
            end
          end
        end
        done = api.post("/api/v1/isos/#{iso_id}/upload/finish", {"sha256" => checksum || ""})
        ClientCommands.show(done, json) { |body| "uploaded #{body["iso"]["name"].as_s}, sha256 #{body["iso"]["sha256"]?.try(&.as_s?) || "-"}\n" }
      end

      private def self.upload_piece(api : Client, iso_id : Int64, offset : Int64, bytes : Bytes) : Int64
        attempt = 0
        loop do
          begin
            return api.put_bytes("/api/v1/isos/#{iso_id}/upload", {"offset" => offset.to_s}, bytes)["offset"].as_i64
          rescue error : ConnectionError | ApiError
            raise error if error.is_a?(ApiError) && error.status < 500
            attempt += 1
            raise Failure.new("the upload stopped at #{offset // (1024 * 1024)} MB: #{error.message}. run the same command again to resume") if attempt >= 3
            sleep (2 * attempt).seconds
          end
        end
      end

      def self.iso_delete(argv : Array(String)) : Int32
        host = nil
        yes = false
        json = false
        banner = "iso delete <name> --host name [--yes] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "host that keeps the ISO") { |value| host = value }
          parser.on("--yes", "skip typing the name to confirm") { yes = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name = Args.exactly(parsed, 1, banner).first
        target = host.to_s.presence || raise UsageError.new("say which host keeps the ISO with --host")
        api = ClientCommands.client
        listing = api.get("/api/v1/hosts/#{URI.encode_path_segment(target)}/isos")
        entry = Rows.list(listing, "isos").find { |item| Rows.cell(item, "name") == name } || raise Failure.new("#{target} has no ISO called #{name}")
        unless yes
          raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
          typed = Prompt.line("type #{name} to delete it from #{target}: ")
          raise Failure.new("that isn't the ISO's name, nothing was deleted") unless typed.strip == name
        end
        response = api.post("/api/v1/isos/#{entry["id"].as_i64}/delete", {} of String => String)
        ClientCommands.show(response, json) { |_body| "deleted #{name} from #{target}\n" }
      end

      def self.vm_create_iso(options : Args::VMCreate) : Int32
        body = {
          "name"      => JSON::Any.new(options.name),
          "iso"       => JSON::Any.new(options.iso.not_nil!),
          "protected" => JSON::Any.new(options.protected),
        }
        options.host.try { |value| body["host"] = JSON::Any.new(value) }
        options.drivers.try { |value| body["drivers"] = JSON::Any.new(value) }
        options.system.try { |value| body["system"] = JSON::Any.new(value) }
        options.firmware.try { |value| body["firmware"] = JSON::Any.new(value) }
        options.tpm.try { |value| body["tpm"] = JSON::Any.new(value) }
        options.vcpus.try { |value| body["vcpus"] = JSON::Any.new(value.to_i64) }
        options.ram_mb.try { |value| body["ram_mb"] = JSON::Any.new(value) }
        options.disk_gb.try { |value| body["disk_gb"] = JSON::Any.new(value) }
        options.address.try { |value| body["address"] = JSON::Any.new(value) }
        api = ClientCommands.client
        ClientCommands.job_result(api, api.post("/api/v1/vms/iso", body), options.wait, options.json, "creating #{options.name} from #{options.iso}")
      end

      def self.vm_eject(argv : Array(String)) : Int32
        json = false
        banner = "vm eject <name> [--json]"
        parsed = Args.scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        name = Args.vm_name!(Args.exactly(parsed, 1, banner).first)
        response = ClientCommands.client.post("/api/v1/vms/#{name}/eject-iso", {} of String => String)
        ClientCommands.show(response, json) do |body|
          ejected = body["ejected"]?.try(&.as_a?).try(&.map { |path| File.basename(path.as_s) }) || [] of String
          ejected.empty? ? "the cd drive on #{name} was already empty, so it boots from its disk\n" : "ejected #{ejected.join(" and ")} from #{name}, so it boots from its disk now\n"
        end
      end
    end
  end
end
