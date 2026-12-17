module Hotdish
  module Snapshots
    class SnapshotName
      def generated_name(taken : Array(String), now : Time = Time.utc) : String
        moment = now
        name = "hd-#{moment.to_s("%Y%m%dT%H%M%SZ")}"
        while taken.includes?(name)
          moment += 1.second
          name = "hd-#{moment.to_s("%Y%m%dT%H%M%SZ")}"
        end
        name
      end

      def clean_description(text : String?) : String
        cleaned = (text || "").gsub(/[[:cntrl:]]+/, " ").strip
        raise ValidationError.new("the description can be at most #{Service::MAX_DESCRIPTION} characters") if cleaned.size > Service::MAX_DESCRIPTION
        cleaned
      end
    end
  end
end
