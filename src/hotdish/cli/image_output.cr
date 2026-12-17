module Hotdish
  module CLI
    class ImageOutput
      def images(json : JSON::Any) : String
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

      def all_systems(json : JSON::Any) : String
        rows = Rows.list(json, "systems").map do |entry|
          arches = Rows.field(entry, "arches").try(&.as_a?).try(&.map(&.as_s).join(" ")) || "-"
          offered = Rows.field(entry, "enabled").try(&.as_bool?) ? "on" : "off"
          default = Rows.field(entry, "default").try(&.as_bool?) ? "yes" : ""
          [Rows.cell(entry, "id"), Rows.cell(entry, "label"), Rows.cell(entry, "username"), arches, offered, default]
        end
        Table.render(["id", "system", "user", "arches", "offered", "default"], rows)
      end

      def custom_rows(json : JSON::Any) : String
        rows = Rows.list(json, "custom").map do |entry|
          used = Rows.field(entry, "used_by").try(&.as_a?).try(&.size) || 0
          offered = Rows.field(entry, "enabled").try(&.as_bool?) ? "on" : "off"
          [Rows.cell(entry, "id"), Rows.cell(entry, "name"), Rows.cell(entry, "arch"), Rows.cell(entry, "behaves_like"), offered, used.to_s, Rows.cell(entry, "url")]
        end
        Table.render(["id", "name", "arch", "like", "offered", "vms", "url"], rows)
      end

      def host_path(host : String?) : String
        target = host.to_s.presence || raise UsageError.new("say which host with --host")
        "/api/v1/hosts/#{URI.encode_path_segment(target)}/images"
      end
    end
  end
end
