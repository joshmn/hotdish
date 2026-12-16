module Hotdish
  module Backups
    module Pipeline
      class ManifestExtra
        def inferred_extra(domain_xml : String, virtual_size : Int64) : Hash(String, String)
          extra = {} of String => String
          facts = DomainXml.facts(domain_xml)
          facts.vcpus.try { |count| extra["vcpus"] = count.to_s }
          facts.memory_mb.try { |memory| extra["ram_mb"] = memory.to_s }
          facts.osinfo.try { |id| extra["osinfo"] = id }
          gib = 1024_i64 * 1024 * 1024
          extra["disk_gb"] = {(virtual_size + gib - 1) // gib, 1_i64}.max.to_s
          extra
        rescue Error
          {} of String => String
        end
      end
    end
  end
end
