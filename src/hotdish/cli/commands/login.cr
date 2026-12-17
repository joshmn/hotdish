module Hotdish
  module CLI
    module Commands
      class Login
        def initialize(@options : Args::Login)
        end

        def call : Int32
          url = Client.parse_url(@options.url).to_s
          token = @options.token_stdin ? Prompt.stdin_line : Prompt.secret("api token (make one in the panel under Settings, API tokens): ")
          raise UsageError.new("you need to give an api token") if token.strip.empty?
          candidate = Client.new(url, token.strip)
          candidate.get("/api/v1/vms")
          Credentials.new(url, token.strip).save
          puts "logged in to #{url}, credentials saved in #{Credentials.path}"
          0
        end
      end
    end
  end
end
