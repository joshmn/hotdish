module Hotdish
  module CLI
    class MediaOutput
      def isos(json : JSON::Any) : String
        rows = Rows.list(json, "isos").map do |entry|
          size = Rows.number(entry, "size_bytes").try { |bytes| "#{(bytes / (1024.0 * 1024 * 1024)).round(2)} GB" } || "-"
          used = Rows.field(entry, "used_by").try(&.as_a?).try(&.map(&.as_s).join(" ")).presence || "-"
          [Rows.cell(entry, "id"), Rows.cell(entry, "name"), size, Rows.cell(entry, "status"), Rows.cell(entry, "source"), used]
        end
        Table.render(["id", "name", "size", "status", "source", "in use by"], rows)
      end

      def systems(json : JSON::Any) : String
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
