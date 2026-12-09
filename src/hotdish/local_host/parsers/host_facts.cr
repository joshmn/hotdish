require "../../host"

module Hotdish
  class LocalHost < Host
    module Parsers
      module HostFacts
        def self.cpu_model(cpuinfo : String) : String?
          cpuinfo.each_line do |line|
            key, separator, value = line.partition(":")
            next if separator.empty?
            next unless key.strip.in?("model name", "Model", "cpu model")
            text = value.strip
            return text unless text.empty?
          end
          nil
        end

        def self.os_name(os_release : String) : String?
          os_release.each_line do |line|
            key, separator, value = line.partition("=")
            next if separator.empty? || key.strip != "PRETTY_NAME"
            text = value.strip.lchop('"').rchop('"').lchop('\'').rchop('\'').strip
            return text unless text.empty?
          end
          nil
        end

        def self.newest_kernel(names : Array(String)) : String?
          names.select { |name| name.matches?(/\A\d+\.\d+/) }.max_by? { |name| version_key(name) }
        end

        def self.version_key(name : String) : Array(Int32)
          name.scan(/\d+/).map { |match| match[0].to_i? || 0 }
        end
      end
    end
  end
end
