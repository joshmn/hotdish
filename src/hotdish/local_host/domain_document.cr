require "xml"
require "../host"

module Hotdish
  class LocalHost < Host
    module DomainDocument
      def self.parse(xml : String, options : XML::ParserOptions = XML::ParserOptions::NONET) : XML::Node
        document = XML.parse(xml, options)
        root = document.root
        raise Host::Error.new("the VM's definition isn't readable") unless root && root.name == "domain"
        document
      rescue error : XML::Error
        raise Host::Error.new("the VM's definition isn't readable: #{error.message}")
      end
    end
  end
end
