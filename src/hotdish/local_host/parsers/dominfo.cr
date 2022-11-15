require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module Dominfo
        record Info,
          name : String,
          uuid : String,
          state : HostTypes::DomainState,
          vcpus : Int32,
          max_memory_kb : Int64,
          memory_kb : Int64,
          autostart : Bool,
          persistent : Bool

        def self.parse(text : String) : Info
          fields = {} of String => String
          text.each_line do |line|
            key, separator, value = line.partition(":")
            next if separator.empty?
            fields[key.strip] = value.strip
          end
          name = fields["Name"]? || raise Error.new("dominfo output has no name")
          Info.new(
            name: name,
            uuid: fields["UUID"]? || "",
            state: HostTypes::DomainState.from_virsh(fields["State"]? || ""),
            vcpus: (fields["CPU(s)"]? || "0").to_i? || 0,
            max_memory_kb: kib(fields["Max memory"]?),
            memory_kb: kib(fields["Used memory"]?),
            autostart: fields["Autostart"]? == "enable",
            persistent: fields["Persistent"]? == "yes"
          )
        end

        def self.to_domain_info(info : Info, macs : Array(String)) : HostTypes::DomainInfo
          HostTypes::DomainInfo.new(
            name: info.name,
            uuid: info.uuid,
            state: info.state,
            vcpus: info.vcpus,
            max_memory_kb: info.max_memory_kb,
            memory_kb: info.memory_kb,
            autostart: info.autostart,
            persistent: info.persistent,
            macs: macs
          )
        end

        private def self.kib(value : String?) : Int64
          return 0_i64 unless value
          value.split(' ').first?.try(&.to_i64?) || 0_i64
        end
      end
    end
  end
end
