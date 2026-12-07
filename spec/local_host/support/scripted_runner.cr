require "../../spec_helper"
require "base64"
require "json"

module SpecSupport
  class ScriptedRunner < Hotdish::Shell::Runner
    record Call, command : String, args : Array(String), input : String?, timeout : Time::Span? = nil

    alias Handler = Proc(String, Array(String), String?, Hotdish::Shell::Result?)

    getter calls = [] of Call
    property fallback_success : Bool = true

    def initialize
      @handlers = [] of Handler
    end

    def self.result(stdout : String = "", stderr : String = "", exit_code : Int32 = 0) : Hotdish::Shell::Result
      Hotdish::Shell::Result.new("", [] of String, stdout, stderr, exit_code, 0.seconds)
    end

    def handle(&block : String, Array(String), String? -> Hotdish::Shell::Result?) : Nil
      @handlers << block
    end

    def on(command : String, *prefix : String, stdout : String = "", stderr : String = "", exit_code : Int32 = 0) : Nil
      on(command, prefix.to_a, stdout: stdout, stderr: stderr, exit_code: exit_code)
    end

    def on(command : String, expected : Array(String) = [] of String, stdout : String = "", stderr : String = "", exit_code : Int32 = 0) : Nil
      handle do |cmd, args, _|
        next unless cmd == command && args[0, expected.size]? == expected
        ScriptedRunner.result(stdout, stderr, exit_code)
      end
    end

    def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
      run(command, args, input, env, nil)
    end

    def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?, timeout : Time::Span?) : Hotdish::Shell::Result
      @calls << Call.new(command, args, input, timeout)
      @handlers.reverse_each do |handler|
        if found = handler.call(command, args, input)
          return Hotdish::Shell::Result.new(command, args, found.stdout, found.stderr, found.exit_code, 0.seconds)
        end
      end
      if fallback_success
        Hotdish::Shell::Result.new(command, args, "", "", 0, 0.seconds)
      else
        Hotdish::Shell::Result.new(command, args, "", "no scripted response", 127, 0.seconds)
      end
    end

    def agent_failure(stderr : String) : Nil
      handle do |command, args, input|
        next unless command == "virsh" && args[0]? == "-q" && input.try(&.includes?("qemu-agent-command"))
        ScriptedRunner.result("", stderr, 0)
      end
    end

    def agent_calls : Array(Call)
      calls.select { |call| call.command == "virsh" && call.args[0]? == "-q" }
    end

    def ran?(command : String) : Bool
      ran?(command, [] of String)
    end

    def ran?(command : String, *prefix : String) : Bool
      ran?(command, prefix.to_a)
    end

    def ran?(command : String, expected : Array(String)) : Bool
      calls.any? { |call| call.command == command && call.args[0, expected.size]? == expected }
    end

    def find(command : String) : Call?
      find(command, [] of String)
    end

    def find(command : String, *prefix : String) : Call?
      find(command, prefix.to_a)
    end

    def find(command : String, expected : Array(String)) : Call?
      calls.find { |call| call.command == command && call.args[0, expected.size]? == expected }
    end

    def commands : Array(String)
      calls.map { |call| "#{call.command} #{call.args.join(" ")}" }
    end
  end

  class AgentScript
    getter commands = [] of String
    getter files = {} of Int64 => IO::Memory
    getter written = {} of String => String
    property exec_results : Hash(String, {Int32, String, String}) = {} of String => {Int32, String, String}
    property pending_polls : Int32 = 0
    property never_exits : Bool = false
    property fsinfo : String? = nil

    @next_pid = 100_i64
    @next_handle = 7_i64
    @polls = {} of Int64 => Int32
    @pids = {} of Int64 => Array(String)
    @paths = {} of Int64 => String

    def install(runner : ScriptedRunner) : Nil
      runner.handle do |command, args, input|
        next unless command == "virsh" && args[0]? == "-q"
        text = input.not_nil!
        payload = text.partition("'")[2].rpartition("'")[0]
        ScriptedRunner.result("virsh # #{text.lines.first}\n#{reply(JSON.parse(payload))}\nvirsh # quit\n\n")
      end
    end

    private def reply(request : JSON::Any) : String
      name = request["execute"].as_s
      commands << name
      arguments = request["arguments"]?
      case name
      when "guest-ping"
        %({"return":{}})
      when "guest-get-fsinfo"
        fsinfo || %({"error":{"class":"CommandNotFound","desc":"the command guest-get-fsinfo has not been found"}})
      when "guest-exec"
        pid = @next_pid
        @next_pid += 1
        argv = [arguments.not_nil!["path"].as_s] + arguments.not_nil!["arg"].as_a.map(&.as_s)
        @pids[pid] = argv
        @polls[pid] = 0
        %({"return":{"pid":#{pid}}})
      when "guest-exec-status"
        pid = arguments.not_nil!["pid"].as_i64
        @polls[pid] += 1
        return %({"return":{"exited":false}}) if never_exits || @polls[pid] <= pending_polls
        argv = @pids[pid]
        key = argv.first == "timeout" ? argv[3..].join(" ") : argv.join(" ")
        code, output, error_output = exec_results[key]? || {0, "", ""}
        %({"return":{"exited":true,"exitcode":#{code},"out-data":"#{Base64.strict_encode(output)}","err-data":"#{Base64.strict_encode(error_output)}"}})
      when "guest-file-open"
        handle = @next_handle
        @next_handle += 1
        @paths[handle] = arguments.not_nil!["path"].as_s
        files[handle] = IO::Memory.new
        %({"return":#{handle}})
      when "guest-file-write"
        handle = arguments.not_nil!["handle"].as_i64
        data = Base64.decode_string(arguments.not_nil!["buf-b64"].as_s)
        files[handle] << data
        %({"return":{"count":#{data.bytesize},"eof":false}})
      when "guest-file-close"
        handle = arguments.not_nil!["handle"].as_i64
        written[@paths[handle]] = files[handle].to_s
        %({"return":{}})
      else
        %({"error":{"class":"CommandNotFound","desc":"the command #{name} has not been found"}})
      end
    end

    def raw_argvs : Array(Array(String))
      @pids.values
    end

    def exec_argvs : Array(Array(String))
      @pids.values.map { |argv| argv.first == "timeout" ? argv[3..] : argv }
    end
  end
end
