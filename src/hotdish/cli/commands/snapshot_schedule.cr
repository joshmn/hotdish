module Hotdish
  module CLI
    module Commands
      class SnapshotSchedule
        def initialize(@options : Args::SnapshotSchedule)
        end

        def call : Int32
          api = ClientCommands.client
          name = @options.name.not_nil!
          path = "/api/v1/vms/#{URI.encode_path_segment(name)}/snapshot-schedule"
          response = if @options.reset
                       api.post("#{path}/reset", {} of String => String)
                     elsif @options.changes.empty?
                       api.get(path)
                     else
                       overrides = {} of String => String
                       api.get(path)["overrides"]?.try(&.as_h?).try &.each do |key, value|
                         raw = value.raw
                         overrides[key] = raw.to_s unless raw.nil?
                       end
                       @options.changes.each { |key, value| value == "default" ? overrides.delete(key) : (overrides[key] = value) }
                       api.post(path, overrides)
                     end
          ClientCommands.show(response, @options.json) { |json| Rows.snapshot_schedule(json, name) }
        end
      end
    end
  end
end
