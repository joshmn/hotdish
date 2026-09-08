require "../host"
require "../shell"
require "../backups/domain_xml"

module Hotdish
  module TrafficControl
    INBOUND  = {"sch_htb", "sch_sfq", "cls_fw"}
    OUTBOUND = {"sch_ingress", "cls_u32", "act_police"}

    class_property probe : Proc(String, Bool) = ->(name : String) { TrafficControl.loadable?(name) }

    def self.loadable?(name : String) : Bool
      return true if Dir.exists?("/sys/module/#{name}")
      Shell.run("modprobe", ["-n", "-q", name], timeout: 5.seconds).success?
    rescue Shell::Error
      false
    end

    def self.check : HostTypes::Shaping
      missing_in = INBOUND.reject { |name| probe.call(name) }
      missing_out = OUTBOUND.reject { |name| probe.call(name) }
      HostTypes::Shaping.new(inbound: missing_in.empty?, outbound: missing_out.empty?, missing: missing_in + missing_out)
    end

    def self.fit(options : Backups::DomainXml::Options, source : String, name : String, & : String ->) : Backups::DomainXml::Options
      wanted = Backups::DomainXml.bandwidth_directions(source)
      return options if wanted.empty?
      support = check
      fitted = options.copy_with(inbound: support.inbound, outbound: support.outbound)
      dropped = Backups::DomainXml.dropped_bandwidth(source, fitted)
      unless dropped.empty?
        speeds = dropped.map { |direction| direction == "inbound" ? "download" : "upload" }.join(" and ")
        yield "left out #{name}'s #{speeds} speed limit, this host's kernel can't enforce it (missing #{support.missing.join(", ")}). The VM wouldn't start with it. Disk limits are kept."
      end
      fitted
    end
  end
end
