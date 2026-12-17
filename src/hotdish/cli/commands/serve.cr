module Hotdish
  module CLI
    module Commands
      class Serve
        def initialize(@options : Args::Serve)
        end

        def call : Int32
          config = Config.load(@options.config_path || Paths.config_file)
          @options.role.try { |role| config.role = role }
          @options.host_driver.try { |driver| config.host_driver = driver }
          Server.start(config)
          0
        end
      end
    end
  end
end
