require "json"
require "../paths"
require "./realtime"
require "./pty"

module Hotdish
  module Realtime
    module RootShell
      KIND = "host_shell"
      TERM = "xterm-256color"

      SUBCOMMAND = "host-shell"

      def self.argv(sudo : Array(String) = ["sudo", "-n"]) : Array(String)
        sudo + [Paths.helper, SUBCOMMAND]
      end

      def self.spawn(cols : Int32, rows : Int32, argv : Array(String) = self.argv) : Pty
        Pty.spawn(argv, {"TERM" => TERM}, cols, rows)
      end

      def self.resize_message(cols : Int32, rows : Int32) : String
        {type: "resize", cols: cols, rows: rows}.to_json
      end

      def self.parse_resize(raw : String) : {Int32, Int32}?
        message = JSON.parse(raw).as_h?
        return unless message && message["type"]?.try(&.as_s?) == "resize"
        cols = message["cols"]?.try(&.as_i?)
        rows = message["rows"]?.try(&.as_i?)
        return unless cols && rows
        {cols.clamp(1, 1000), rows.clamp(1, 1000)}
      rescue JSON::ParseException
        nil
      end
    end
  end
end
