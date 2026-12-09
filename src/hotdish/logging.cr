require "log"
require "json"

module Hotdish
  class JSONLogFormatter
    extend Log::Formatter

    def self.format(entry : Log::Entry, io : IO) : Nil
      JSON.build(io) do |json|
        json.object do
          json.field "ts", entry.timestamp.to_rfc3339(fraction_digits: 3)
          json.field "level", entry.severity.label.downcase
          json.field "source", entry.source unless entry.source.empty?
          json.field "msg", entry.message
          entry.context.each { |key, value| json.field key.to_s, value.to_s unless value.raw.nil? || entry.data[key]? }
          entry.data.each { |key, value| json.field key.to_s, value.to_s unless value.raw.nil? }
          if error = entry.exception
            json.field "error", error.message
            json.field "error_class", error.class.name
          end
        end
      end
    end
  end

  def self.setup_logging(level : Log::Severity = Log::Severity::Info, io : IO = STDOUT) : Nil
    backend = Log::IOBackend.new(io, formatter: JSONLogFormatter)
    Log.setup(level, backend)
  end
end
