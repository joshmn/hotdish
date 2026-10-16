require "uri"
require "./args"
require "./client_commands"
require "./rows"
require "./table"
require "./prompt"

module Hotdish
  module CLI
    module ImageCommands
      OS_USAGE     = "usage: hotdish os list|enable|disable|default"
      IMAGE_USAGE  = "usage: hotdish image list|download|refresh|delete|custom"
      CUSTOM_USAGE = "usage: hotdish image custom list|add|edit|delete"

      def self.os(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"    then os_list(args)
        when "enable"  then os_action(args, "enable", "is on and offered for new vms")
        when "disable" then os_action(args, "disable", "is off and hidden from new vms")
        when "default" then os_action(args, "default", "is the default for new vms now")
        else
          raise UsageError.new(OS_USAGE)
        end
      end

      def self.os_list(argv : Array(String)) : Int32
        json = false
        all = false
        banner = "os list [--all] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--all", "include systems that are switched off") { all = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        Args.exactly(parsed, 0, banner)
        api = ClientCommands.client
        if all
          ClientCommands.show(api.get("/api/v1/images"), json) { |body| all_systems(body) }
        else
          ClientCommands.show(api.get("/api/v1/os"), json) { |body| MediaCommands.systems(body) }
        end
      end

      def self.all_systems(json : JSON::Any) : String
        rows = Rows.list(json, "systems").map do |entry|
          arches = Rows.field(entry, "arches").try(&.as_a?).try(&.map(&.as_s).join(" ")) || "-"
          offered = Rows.field(entry, "enabled").try(&.as_bool?) ? "on" : "off"
          default = Rows.field(entry, "default").try(&.as_bool?) ? "yes" : ""
          [Rows.cell(entry, "id"), Rows.cell(entry, "label"), Rows.cell(entry, "username"), arches, offered, default]
        end
        Table.render(["id", "system", "user", "arches", "offered", "default"], rows)
      end

      def self.os_action(argv : Array(String), action : String, done : String) : Int32
        json = false
        banner = "os #{action} <id> [--json]"
        parsed = Args.scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        id = Args.exactly(parsed, 1, banner).first
        response = ClientCommands.client.post("/api/v1/os/#{URI.encode_path_segment(id)}/#{action}", {} of String => String)
        ClientCommands.show(response, json) { |body| "#{body["system"]?.try { |system| Rows.cell(system, "label") } || id} #{done}\n" }
      end

      def self.image(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"     then image_list(args)
        when "download" then image_fetch(args, "download")
        when "refresh"  then image_fetch(args, "refresh")
        when "delete"   then image_delete(args)
        when "custom"   then custom(args)
        else
          raise UsageError.new(IMAGE_USAGE)
        end
      end

      def self.host_path(host : String?) : String
        target = host.to_s.presence || raise UsageError.new("say which host with --host")
        "/api/v1/hosts/#{URI.encode_path_segment(target)}/images"
      end

      def self.images(json : JSON::Any) : String
        lines = [] of String
        if error = json["error"]?.try(&.as_s?)
          lines << error
        end
        rows = Rows.list(json, "images").map do |entry|
          size = Rows.number(entry, "size_bytes").try { |bytes| "#{(bytes / (1024.0 * 1024 * 1024)).round(2)} GB" } || "-"
          used = Rows.field(entry, "used_by").try(&.as_a?).try(&.size) || 0
          state = Rows.cell(entry, "state")
          [Rows.cell(entry, "os_id"), Rows.cell(entry, "label"), Rows.cell(entry, "file"), state, size, Rows.time(entry, "downloaded_at"), used.to_s]
        end
        lines << Table.render(["os", "system", "file", "state", "size", "downloaded", "vms"], rows)
        lines.join("\n")
      end

      def self.image_list(argv : Array(String)) : Int32
        host = nil
        json = false
        banner = "image list --host name [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "the host whose images to list") { |value| host = value }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        Args.exactly(parsed, 0, banner)
        ClientCommands.show(ClientCommands.client.get(host_path(host)), json) { |body| images(body) }
      end

      def self.image_fetch(argv : Array(String), action : String) : Int32
        host = nil
        wait = false
        json = false
        banner = "image #{action} <os> --host name [--wait] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "the host that downloads it") { |value| host = value }
          parser.on("--wait", "stay and show progress until the download finishes") { wait = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        os = Args.exactly(parsed, 1, banner).first
        api = ClientCommands.client
        response = api.post("#{host_path(host)}/#{action}", {"os" => os})
        ClientCommands.job_result(api, response, wait, json, "#{action == "refresh" ? "refreshing" : "downloading"} #{os} on #{host}")
      end

      def self.image_delete(argv : Array(String)) : Int32
        host = nil
        yes = false
        json = false
        banner = "image delete <file> --host name [--yes] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--host NAME", "the host that keeps it") { |value| host = value }
          parser.on("--yes", "skip typing the name to confirm") { yes = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        file = Args.exactly(parsed, 1, banner).first
        path = host_path(host)
        unless yes
          raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
          typed = Prompt.line("type #{file} to delete it from #{host}: ")
          raise Failure.new("that isn't the file name, nothing was deleted") unless typed.strip == file
        end
        response = ClientCommands.client.post("#{path}/delete", {"file" => file})
        ClientCommands.show(response, json) { |_body| "deleted #{file} from #{host}\n" }
      end

      def self.custom(rest : Array(String)) : Int32
        sub = rest.first?
        args = rest[1..]? || [] of String
        case sub
        when "list"   then custom_list(args)
        when "add"    then custom_add(args)
        when "edit"   then custom_edit(args)
        when "delete" then custom_delete(args)
        when "-h", "--help"
          raise HelpRequested.new(CUSTOM_USAGE)
        else
          raise UsageError.new(CUSTOM_USAGE)
        end
      end

      def self.custom_rows(json : JSON::Any) : String
        rows = Rows.list(json, "custom").map do |entry|
          used = Rows.field(entry, "used_by").try(&.as_a?).try(&.size) || 0
          offered = Rows.field(entry, "enabled").try(&.as_bool?) ? "on" : "off"
          [Rows.cell(entry, "id"), Rows.cell(entry, "name"), Rows.cell(entry, "arch"), Rows.cell(entry, "behaves_like"), offered, used.to_s, Rows.cell(entry, "url")]
        end
        Table.render(["id", "name", "arch", "like", "offered", "vms", "url"], rows)
      end

      def self.custom_list(argv : Array(String)) : Int32
        json = false
        banner = "image custom list [--json]"
        parsed = Args.scan(argv, banner) { |parser| parser.on("--json", "print the raw api response as json") { json = true } }
        Args.exactly(parsed, 0, banner)
        ClientCommands.show(ClientCommands.client.get("/api/v1/images"), json) { |body| custom_rows(body) }
      end

      def self.custom_add(argv : Array(String)) : Int32
        checksum = nil
        arch = "amd64"
        like = nil
        json = false
        banner = "image custom add <name> <https-url> --checksum hex --like ubuntu|debian|rhel [--arch amd64|arm64] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--checksum HEX", "sha256 or sha512 checksum from the download page") { |value| checksum = value }
          parser.on("--like FAMILY", "which family it behaves like: ubuntu, debian or rhel") { |value| like = value }
          parser.on("--arch ARCH", "amd64 (default) or arm64") { |value| arch = value }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        name, url = Args.exactly(parsed, 2, banner)
        raise UsageError.new("give the image's checksum with --checksum") unless checksum
        raise UsageError.new("say which family the image behaves like, with --like ubuntu, debian or rhel") unless like
        body = {"name" => name, "url" => url, "checksum" => checksum.to_s, "arch" => arch, "behaves_like" => like.to_s}
        response = ClientCommands.client.post("/api/v1/images/custom", body)
        ClientCommands.show(response, json) { |done| "added #{Rows.cell(done["image"], "name")} with id #{Rows.cell(done["image"], "id")}\n" }
      end

      def self.custom_edit(argv : Array(String)) : Int32
        name = nil
        url = nil
        checksum = nil
        json = false
        banner = "image custom edit <id> [--name text] [--url https-url] [--checksum hex] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--name TEXT", "new name") { |value| name = value }
          parser.on("--url URL", "new https download link") { |value| url = value }
          parser.on("--checksum HEX", "new sha256 or sha512 checksum") { |value| checksum = value }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        id = Args.exactly(parsed, 1, banner).first
        body = {} of String => String
        name.try { |value| body["name"] = value }
        url.try { |value| body["url"] = value }
        checksum.try { |value| body["checksum"] = value }
        raise UsageError.new("give at least one of --name, --url or --checksum to change") if body.empty?
        response = ClientCommands.client.post("/api/v1/images/custom/#{URI.encode_path_segment(id)}", body)
        ClientCommands.show(response, json) { |done| "saved #{Rows.cell(done["image"], "name")}\n" }
      end

      def self.custom_delete(argv : Array(String)) : Int32
        yes = false
        json = false
        banner = "image custom delete <id> [--yes] [--json]"
        parsed = Args.scan(argv, banner) do |parser|
          parser.on("--yes", "skip typing the name to confirm") { yes = true }
          parser.on("--json", "print the raw api response as json") { json = true }
        end
        id = Args.exactly(parsed, 1, banner).first
        unless yes
          raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
          typed = Prompt.line("type #{id} to delete it: ")
          raise Failure.new("that isn't the id, nothing was deleted") unless typed.strip == id
        end
        response = ClientCommands.client.post("/api/v1/images/custom/#{URI.encode_path_segment(id)}/delete", {} of String => String)
        ClientCommands.show(response, json) { |_body| "deleted #{id}\n" }
      end
    end
  end
end
