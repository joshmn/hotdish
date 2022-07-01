module Hotdish
  module CLI
    def self.run(argv : Array(String)) : Nil
      case argv.first?
      when "version"
        puts VERSION
      else
        STDERR.puts "usage: hotdish <command>"
        exit 1
      end
    end
  end
end
