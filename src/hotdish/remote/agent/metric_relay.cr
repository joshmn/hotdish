require "http/server"
require "./client"

module Hotdish
  module Remote
    module Agent
      module MetricRelay
        MAX_BYTES = 512 * 1024

        def self.start(client : Client, dir : String = File.join(Paths.host, "metrics")) : HTTP::Server?
          Dir.mkdir_p(dir, 0o700)
          File.chmod(dir, 0o700)
          path = File.join(dir, "report.sock")
          server = HTTP::Server.new do |context|
            status, message = forward(client, context.request)
            context.response.headers["Connection"] = "close"
            context.response.status_code = status
            context.response.content_type = "application/json"
            context.response.print(status == 202 ? {message: message}.to_json : {error: message}.to_json)
          end
          server.bind_unix(path)
          File.chmod(path, 0o600)
          spawn(name: "remote-agent-metric-relay") { server.listen unless server.closed? }
          server
        rescue error : IO::Error | ArgumentError
          server.try(&.close)
          Log.warn { "couldn't open the metrics socket: #{error.message}" }
          nil
        end

        private def self.forward(client : Client, request : HTTP::Request) : {Int32, String}
          return {404, "Use POST /report."} unless request.method == "POST" && request.path == "/report"
          auth = request.headers["Authorization"]? || ""
          return {401, "A reporting key is required."} unless auth.matches?(/\ABearer hdm_[a-z0-9_-]{43}\z/i)
          body = request.body
          return {400, "Send a JSON report."} unless body
          text = IO::Sized.new(body, MAX_BYTES + 1).gets_to_end
          return {413, "Report exceeds the size limit."} if text.bytesize > MAX_BYTES
          return {400, "Send a UTF-8 report."} unless text.valid_encoding?
          result = client.ask("report_metrics", {key: auth[7..], body: text}, Protocol.timeout("report_metrics"))
          {result["status"].as_i, result["message"].as_s}
        rescue Error | Transport::Closed | IO::Error
          {503, "The panel is unavailable. Try again later."}
        end
      end
    end
  end
end
