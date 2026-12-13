module Hotdish
  module CLI
    module Table
      def self.render(headers : Array(String), rows : Array(Array(String))) : String
        clean = rows.map(&.map(&.gsub(/[\r\n\t]+/, " ")))
        widths = headers.map_with_index do |header, index|
          clean.reduce(header.size) { |memo, row| Math.max(memo, row[index]?.try(&.size) || 0) }
        end
        lines = ([headers] + clean).map do |row|
          row.map_with_index { |cell, index| index == row.size - 1 ? cell : cell.ljust(widths[index]) }.join("  ").rstrip
        end
        lines << "nothing to show" if rows.empty?
        lines.join("\n")
      end
    end
  end
end
