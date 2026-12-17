module Hotdish
  module VMs
    class IsoSystem
      def system?(id : String) : IsoInstalls::System?
        IsoInstalls::SYSTEMS.find { |system| system.id == id }
      end

      def ipv6_note(host : Host) : String?
        return nil if host.ipv6? && host.supports?("iso_ipv6")
        "#{host.name} has an IPv6 block, but its agent is too old to give ISO-installed VMs an IPv6 address, so this VM only gets IPv4. Update the agent on #{host.name} to fix that"
      end
    end
  end
end
