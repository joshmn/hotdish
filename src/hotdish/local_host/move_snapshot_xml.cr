require "xml"
require "../host"
require "../paths"

module Hotdish
  class LocalHost < Host
    module MoveSnapshotXml
      NAME = /\Ahd-\d{8}T\d{6}Z\z/

      def self.prepare(snapshot : HostTypes::MoveSnapshot, domain_xml : String, files : Set(String)) : String
        raise Error.new("#{snapshot.name} isn't a snapshot name Hot Dish makes") unless NAME.matches?(snapshot.name)
        document = XML.parse(snapshot.xml, XML::ParserOptions::NOBLANKS | XML::ParserOptions::NONET)
        root = document.root
        raise Error.new("the description of #{snapshot.name} isn't a libvirt snapshot") unless root && root.name == "domainsnapshot"
        named = root.xpath_node("name").try(&.content.strip)
        raise Error.new("the description of #{snapshot.name} names #{named || "nothing"} instead") unless named == snapshot.name
        external = 0
        root.xpath_nodes("disks/disk").each do |disk|
          next unless disk["snapshot"]? == "external"
          source = disk.xpath_node("source") || raise Error.new("#{snapshot.name} has a disk layer without a file")
          file = source["file"]? || raise Error.new("#{snapshot.name} has a disk layer without a file")
          base = File.basename(file)
          raise Error.new("#{snapshot.name} uses #{base}, which wasn't copied") unless files.includes?(base)
          source["file"] = File.join(Paths.disks, base)
          external += 1
        end
        raise Error.new("#{snapshot.name} has no disk layers, so it can't be set up again") if external == 0
        root.xpath_nodes("domain").each(&.unlink)
        root.xpath_nodes("inactiveDomain").each(&.unlink)
        body = strip_declaration(root.to_xml)
        domain = strip_declaration(domain_xml).strip
        raise Error.new("the new definition isn't a libvirt domain") unless domain.starts_with?("<domain")
        closing = body.rindex("</domainsnapshot>") || raise Error.new("the description of #{snapshot.name} is cut off")
        result = body[0, closing] + domain + "\n" + body[closing..]
        XML.parse(result, XML::ParserOptions::NONET)
        result
      rescue error : XML::Error
        raise Error.new("couldn't read the description of #{snapshot.name}: #{error.message}")
      end

      private def self.strip_declaration(text : String) : String
        text.sub(/\A\s*<\?xml[^>]*\?>\s*/, "")
      end
    end
  end
end
