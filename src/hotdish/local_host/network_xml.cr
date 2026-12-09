require "xml"
require "../host"

module Hotdish
  class LocalHost < Host
    module NetworkXML
      def self.render(name : String, bridge : String) : String
        XML.build(indent: "  ") do |builder|
          builder.element("network") do
            builder.element("name") { builder.text(name) }
            builder.element("bridge", name: bridge, stp: "on", delay: "0")
          end
        end
      end
    end
  end
end
