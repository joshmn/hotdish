require "./import_survey"
require "./import_run"
require "./import_copy"
require "json"
require "xml"
require "file_utils"
require "../host"
require "../paths"
require "../shell"
require "./virsh"
require "./import_xml"
require "./disk_moves"

module Hotdish
  class LocalHost < Host
    module ImportText
      record Address, interface : String, address : String

      SECTION = "--hotdish--"
      SCRIPT  = "ip -o addr show scope global; echo #{SECTION}; ip route show default; echo #{SECTION}; getent passwd"

      def self.sections(text : String) : {String, String, String}
        parts = text.split(SECTION)
        {parts[0]? || "", parts[1]? || "", parts[2]? || ""}
      end

      def self.addresses(text : String) : Array(Address)
        text.lines.compact_map do |line|
          fields = line.split
          next unless fields.size >= 4 && fields[2].in?("inet", "inet6")
          Address.new(fields[1].rstrip(':'), fields[3])
        end
      end

      def self.gateway(text : String) : String?
        text.each_line do |line|
          fields = line.split
          index = fields.index("via")
          return fields[index + 1]? if fields.first? == "default" && index
        end
        nil
      end

      def self.users(text : String) : Array(String)
        text.lines.compact_map do |line|
          fields = line.strip.split(':')
          next unless fields.size >= 7
          uid = fields[2].to_i? || next
          next unless uid >= 1000 && uid < 60000
          next if fields[6].ends_with?("nologin") || fields[6].ends_with?("false")
          fields[0]
        end
      end

      def self.notes(path : String, text : String) : Array(String)
        text.lines.compact_map do |line|
          stripped = line.strip
          next if stripped.empty? || stripped.starts_with?('#')
          next unless stripped.includes?("virsh") || stripped.includes?("virt-install")
          "#{path} runs: #{stripped[0, 160]}"
        end
      end
    end

    property import_note_paths : Array(String) = ["/etc/crontab", "/etc/cron.d", "/etc/systemd/system"]
    property import_copy_timeout : Time::Span = 24.hours
    property import_poll_interval : Time::Span = 2.seconds

    def import_survey(names : Array(String)) : HostTypes::ImportSurvey
      ImportSurvey.new(self).import_survey(names)
    end

    def import_domain(spec : HostTypes::ImportSpec, reporter : Jobs::Reporter) : String
      ImportRun.new(self).import_domain(spec, reporter)
    end

    def import_revert(name : String, xml : String) : Nil
      ImportRun.new(self).import_revert(name, xml)
    end
  end
end
