module Hotdish
  module VMs
    class ImageUsage
      def refusal(host : Host, label : String, used : Array(String), rescue_for : Array(String)) : String
        reasons = [] of String
        unless used.empty?
          reasons << "#{names(used)} #{used.size == 1 ? "was" : "were"} made from it and #{used.size == 1 ? "needs" : "need"} it to reinstall"
        end
        unless rescue_for.empty?
          reasons << "#{names(rescue_for)} #{rescue_for.size == 1 ? "boots" : "boot"} it for rescue mode"
        end
        "#{host.name} still needs #{label}: #{reasons.join(", and ")}"
      end

      def names(list : Array(String)) : String
        return list.first? || "" if list.size < 2
        "#{list[0..-2].join(", ")} and #{list.last}"
      end
    end
  end
end
