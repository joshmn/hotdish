require "../../spec_helper"
require "./scripted_runner"
require "./builders"
require "./stubs"
require "../../../src/hotdish/local_host/local_host"

module SpecSupport
  class Harness
    getter runner : ScriptedRunner
    getter agent : AgentScript
    getter host : Hotdish::LocalHost
    getter reporter : Hotdish::Jobs::MemoryReporter
    getter root : String

    def initialize(domain_state : String = "running")
      @root = SpecSupport.tmpdir
      Hotdish::Paths.root = @root
      @runner = ScriptedRunner.new
      @agent = AgentScript.new
      @agent.install(@runner)
      @agent.exec_results["cloud-init status --wait"] = {0, "status: done\n", ""}
      @reporter = Hotdish::Jobs::MemoryReporter.new
      @host = Hotdish::LocalHost.new(1_i64, "local")
      @host.poll_interval = 0.seconds
      @host.progress_interval = 0.seconds
      @host.agent.poll_interval = 0.seconds
      @host.agent.max_poll_interval = 1.millisecond
      @host.skip_ip_filter = false
      @state = domain_state
      install_defaults
      Hotdish::Shell.runner = @runner
    end

    def state=(value : String) : Nil
      @state = value
    end

    private def install_defaults : Nil
      runner.on("virsh", "-c", "qemu:///system", "domuuid", stdout: "a0916f9c-947b-4d33-92ca-299ca7b9e78b\n")
      runner.handle do |command, args, _|
        next unless command == "virsh"
        case args[2]?
        when "domstate"
          ScriptedRunner.result("#{@state}\n")
        when "dumpxml"
          ScriptedRunner.result(SpecSupport.fixture("local_host/dumpxml_bridge_shutoff.xml").gsub("52:54:00:aa:bb:04", "52:54:00:aa:bb:10"))
        when "domblklist"
          ScriptedRunner.result(SpecSupport.fixture("local_host/domblklist_details.txt"))
        end
      end
      runner.handle do |command, args, _|
        next unless command == "cloud-localds"
        File.write(args[1], "iso")
        ScriptedRunner.result
      end
      runner.handle do |command, args, _|
        next unless command == "qemu-img" && args[0] == "convert"
        File.write(args[-1], "disk")
        ScriptedRunner.result
      end
    end
  end
end
