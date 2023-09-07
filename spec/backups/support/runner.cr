class ScriptedRunner < Hotdish::Shell::Runner
  record Call, command : String, args : Array(String), input : String?, timeout : Time::Span? = nil
  alias Handler = Proc(Array(String), Hotdish::Shell::Result?)

  getter calls = [] of Call
  @handlers = [] of {String, Array(String), Handler}
  @passthrough = Set(String).new
  @real = Hotdish::Shell::ProcessRunner.new
  @timeout : Time::Span? = nil

  def passthrough(*commands : String) : Nil
    commands.each { |command| @passthrough << command }
  end

  def on(command : String, prefix : Array(String) = [] of String, stdout : String = "", stderr : String = "", exit_code : Int32 = 0) : Nil
    @handlers << {command, prefix, ->(args : Array(String)) { Hotdish::Shell::Result.new(command, args, stdout, stderr, exit_code, 0.seconds).as(Hotdish::Shell::Result?) }}
  end

  def handle(command : String, prefix : Array(String) = [] of String, &block : Array(String) -> {String, Int32}) : Nil
    @handlers << {command, prefix, ->(args : Array(String)) {
      stdout, code = block.call(args)
      Hotdish::Shell::Result.new(command, args, stdout, code == 0 ? "" : "scripted failure", code, 0.seconds).as(Hotdish::Shell::Result?)
    }}
  end

  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?, timeout : Time::Span?) : Hotdish::Shell::Result
    @timeout = timeout
    run(command, args, input, env)
  end

  def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
    @calls << Call.new(command, args, input, @timeout)
    @timeout = nil
    return @real.run(command, args, input, env) if @passthrough.includes?(command)
    @handlers.reverse_each do |(name, prefix, handler)|
      next unless name == command && args[0, prefix.size]? == prefix
      result = handler.call(args)
      return result if result
    end
    Hotdish::Shell::Result.new(command, args, "", "no scripted response for #{command} #{args.join(" ")}", 127, 0.seconds)
  end

  def ran?(command : String, *args : String) : Bool
    @calls.any? { |call| call.command == command && call.args[0, args.size]? == args.to_a }
  end

  def count(command : String, *args : String) : Int32
    @calls.count { |call| call.command == command && call.args[0, args.size]? == args.to_a }
  end
end
