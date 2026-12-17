module Hotdish
  module Web
    module Presenters
      module HostPresenter
        class SystemText
          def cpu_name(model : String?) : String?
            text = model.try(&.strip) || return
            text = text.gsub(/\((R|TM|tm|r)\)/, "").gsub(/\s*@.*\z/, "").gsub(/\b\d+-Core\b/i, "")
            text = text.gsub(/\b(Processor|CPU)\b/, "").sub(/\A(AMD|Intel|Ampere)\s+/, "")
            text = text.squeeze(' ').strip
            text.empty? ? nil : text
          end

          def hardware_text(model : String?, threads : Int32?, memory_bytes : Int64?, sockets : Int32? = nil) : String?
            parts = [] of String
            if name = cpu_name(model)
              parts << (sockets && sockets > 1 ? "#{sockets} x #{name}" : name)
            elsif threads
              parts << "#{threads} CPU threads"
            end
            parts << "#{ram_text(memory_bytes)} RAM" if memory_bytes
            parts.empty? ? nil : parts.join(", ")
          end

          def ram_text(bytes : Int64) : String
            gib = bytes / (1024.0 * 1024 * 1024)
            return Hotdish::Web::Params.size_text(bytes // (1024 * 1024)) if gib < 10
            gib >= 1024 ? "#{(gib / 1024).round(1).to_s.chomp(".0")} TB" : "#{gib.round.to_i} GB"
          end

          def os_text(name : String?) : String?
            text = name.try(&.strip) || return
            text = text.sub("GNU/Linux ", "").gsub(/\s*\([^)]*\)/, "").sub(/\s+LTS\z/, "")
            text = text.sub(/(\d+\.\d+)\.\d+/, "\\1").strip
            text.empty? ? nil : text
          end

          def kernel_short(version : String?) : String?
            version.try { |text| text[/\A\d+\.\d+/]? }
          end

          def kernel_plain(version : String) : String
            version[/\A\d+\.\d+(\.\d+)?(-\d+)?/]? || version
          end

          def version_key(version : String) : Array(Int32)
            version.scan(/\d+/).map { |match| match[0].to_i? || 0 }
          end

          def system_text(os_name : String?, kernel : String?, arch : String?) : String
            os = os_text(os_name)
            short = kernel_short(kernel)
            return "#{os}, kernel #{short}" if os && short
            os || (short ? "Kernel #{short}" : nil) || arch || "-"
          end

          def kernel_waiting(installed : String?, running : String?) : String?
            return unless installed && running
            return if installed == running
            newer = version_key(installed) <=> version_key(running)
            return unless newer > 0
            "#{kernel_plain(installed)} installed, running #{kernel_plain(running)}"
          end
        end
      end
    end
  end
end
