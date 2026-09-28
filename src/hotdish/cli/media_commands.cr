require "./args"
require "./client_commands"
require "./rows"
require "./table"

module Hotdish
  module CLI
    module MediaCommands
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
    end
  end
end
