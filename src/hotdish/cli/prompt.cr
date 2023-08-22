require "./errors"

module Hotdish
  module CLI
    module Prompt
      def self.line(label : String) : String
        STDERR.print label
        STDERR.flush
        STDIN.gets.try(&.chomp) || raise Failure.new("nothing was typed")
      end

      def self.secret(label : String) : String
        STDERR.print label
        STDERR.flush
        value = if STDIN.tty?
                  STDIN.noecho { STDIN.gets }
                else
                  STDIN.gets
                end
        STDERR.puts if STDIN.tty?
        value.try(&.chomp) || raise Failure.new("nothing was typed")
      end

      def self.confirmed_secret(label : String) : String
        first = secret(label)
        second = secret("again: ")
        raise Failure.new("the two entries didn't match") unless first == second
        first
      end

      def self.stdin_line : String
        STDIN.gets.try(&.chomp) || raise Failure.new("stdin is empty")
      end
    end
  end
end
