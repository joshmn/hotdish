require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Domblklist
        record Row, type : String, device : String, target : String, source : String?

        def self.parse(text : String) : Array(Row)
          rows = [] of Row
          text.each_line do |line|
            fields = line.split
            next unless fields.size >= 4
            next if fields[0] == "Type" || fields[0].starts_with?("---")
            source = fields[3..].join(" ")
            rows << Row.new(fields[0], fields[1], fields[2], source == "-" ? nil : source)
          end
          rows
        end

        def self.disk_target(rows : Array(Row), path : String) : String?
          disks = rows.select { |row| row.device == "disk" }
          (disks.find { |row| row.source == path } || disks.first?).try(&.target)
        end

        def self.cdrom_target(rows : Array(Row)) : String?
          rows.find { |row| row.device == "cdrom" }.try(&.target)
        end
      end
    end
  end
end
