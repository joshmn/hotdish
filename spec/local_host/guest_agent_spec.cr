require "../spec_helper"
require "./support/stubs"
require "./support/scripted_runner"
require "../../src/hotdish/local_host/local_host"

private def agent_payload(runner : SpecSupport::ScriptedRunner, execute : String) : String
  call = runner.agent_calls.find { |entry| entry.input.not_nil!.includes?("\"#{execute}\"") }.not_nil!
  call.input.not_nil!.partition("'")[2].rpartition("'")[0]
end

private def agent_with(script : SpecSupport::AgentScript) : {Hotdish::LocalHost::GuestAgent, SpecSupport::ScriptedRunner}
  runner = SpecSupport::ScriptedRunner.new
  script.install(runner)
  Hotdish::Shell.runner = runner
  agent = Hotdish::LocalHost::GuestAgent.new
  agent.poll_interval = 1.millisecond
  agent.max_poll_interval = 2.milliseconds
  {agent, runner}
end

describe Hotdish::LocalHost::GuestAgent do
  describe "#ping" do
    it "is true when the agent answers" do
      agent, runner = agent_with(SpecSupport::AgentScript.new)
      agent.ping("web01").should be_true
      call = runner.agent_calls.first
      call.args.should eq(["-q", "-c", "qemu:///system"])
      call.input.should eq("qemu-agent-command web01 --timeout 5 '{\"execute\":\"guest-ping\"}'\nquit\n")
      call.timeout.should eq(10.seconds)
    end

    it "is false when virsh fails" do
      runner = SpecSupport::ScriptedRunner.new
      runner.agent_failure("error: Guest agent is not responding: QEMU guest agent is not connected")
      Hotdish::Shell.runner = runner
      Hotdish::LocalHost::GuestAgent.new.ping("web01").should be_false
    end

    it "is true when virsh only complains it can't write its history cache" do
      runner = SpecSupport::ScriptedRunner.new
      runner.on("virsh", "-q", stdout: "virsh # x\n{\"return\":{}}\nvirsh # quit\n\n", stderr: "error: Failed to create '/var/lib/hotdish/.cache/libvirt/virsh': Permission denied\n")
      Hotdish::Shell.runner = runner
      Hotdish::LocalHost::GuestAgent.new.ping("web01").should be_true
    end

    it "is false when the reply is an error" do
      runner = SpecSupport::ScriptedRunner.new
      runner.on("virsh", "-q", stdout: "virsh # x\n{\"error\":{\"class\":\"GenericError\",\"desc\":\"nope\"}}\nvirsh # quit\n\n")
      Hotdish::Shell.runner = runner
      Hotdish::LocalHost::GuestAgent.new.ping("web01").should be_false
    end
  end

  describe "#exec" do
    it "starts the command, polls the status and decodes the output" do
      script = SpecSupport::AgentScript.new
      script.pending_polls = 2
      script.exec_results["uname -a"] = {0, "Linux web01 6.8.0\n", "warning\n"}
      agent, _ = agent_with(script)
      result = agent.exec("web01", ["uname", "-a"])
      result.exit_code.should eq(0)
      result.stdout.should eq("Linux web01 6.8.0\n")
      result.stderr.should eq("warning\n")
      result.timed_out.should be_false
      script.commands.should eq(["guest-exec", "guest-exec-status", "guest-exec-status", "guest-exec-status"])
    end

    it "sends path, args, capture-output and base64 stdin" do
      script = SpecSupport::AgentScript.new
      agent, runner = agent_with(script)
      agent.exec("web01", ["/bin/cat", "-n"], input: "hello\n")
      request = JSON.parse(agent_payload(runner, "guest-exec"))
      request["execute"].as_s.should eq("guest-exec")
      request["arguments"]["path"].as_s.should eq("/bin/cat")
      request["arguments"]["arg"].as_a.map(&.as_s).should eq(["-n"])
      request["arguments"]["capture-output"].as_bool.should be_true
      Base64.decode_string(request["arguments"]["input-data"].as_s).should eq("hello\n")
    end

    it "omits input-data without stdin" do
      script = SpecSupport::AgentScript.new
      agent, runner = agent_with(script)
      agent.exec("web01", ["true"])
      request = JSON.parse(agent_payload(runner, "guest-exec"))
      request["arguments"].as_h.has_key?("input-data").should be_false
    end

    it "reports a nonzero exit code" do
      script = SpecSupport::AgentScript.new
      script.exec_results["false"] = {1, "", "boom"}
      agent, _ = agent_with(script)
      result = agent.exec("web01", ["false"])
      result.exit_code.should eq(1)
      result.success?.should be_false
      result.stderr.should eq("boom")
    end

    it "times out when the command never exits" do
      script = SpecSupport::AgentScript.new
      script.never_exits = true
      agent, _ = agent_with(script)
      result = agent.exec("web01", ["sleep", "999"], timeout: 30.milliseconds)
      result.timed_out.should be_true
      result.exit_code.should eq(-1)
      result.success?.should be_false
    end

    it "redacts secrets from output and from logged args" do
      script = SpecSupport::AgentScript.new
      script.exec_results["tailscale up --auth-key=tskey-secret"] = {1, "bad key tskey-secret\n", ""}
      agent, runner = agent_with(script)
      result = agent.exec("web01", ["tailscale", "up", "--auth-key=tskey-secret"], redact: ["tskey-secret"])
      result.stdout.should eq("bad key [redacted]\n")
      runner.calls.any?(&.args.join(" ").includes?("tskey-secret")).should be_false
    end

    it "decodes invalid utf-8 without raising" do
      runner = SpecSupport::ScriptedRunner.new
      runner.handle do |_, _, input|
        request = JSON.parse(input.not_nil!.partition("'")[2].rpartition("'")[0]) rescue next
        case request["execute"].as_s
        when "guest-exec"        then SpecSupport::ScriptedRunner.result("virsh # x\n{\"return\":{\"pid\":5}}\nvirsh # quit\n")
        when "guest-exec-status" then SpecSupport::ScriptedRunner.result("virsh # x\n{\"return\":{\"exited\":true,\"exitcode\":0,\"out-data\":\"#{Base64.strict_encode(Bytes[0x68, 0xFF, 0x69])}\"}}\nvirsh # quit\n")
        end
      end
      Hotdish::Shell.runner = runner
      result = Hotdish::LocalHost::GuestAgent.new.exec("web01", ["x"])
      result.stdout.should eq("h�i")
    end

    it "raises AgentUnavailable when the guest agent is not connected" do
      runner = SpecSupport::ScriptedRunner.new
      runner.agent_failure("error: Guest agent is not responding: QEMU guest agent is not connected")
      Hotdish::Shell.runner = runner
      expect_raises(Hotdish::Host::AgentUnavailable) { Hotdish::LocalHost::GuestAgent.new.exec("web01", ["true"]) }
    end

    it "raises NotFound for an unknown domain" do
      runner = SpecSupport::ScriptedRunner.new
      runner.agent_failure("error: failed to get domain 'nope'")
      Hotdish::Shell.runner = runner
      expect_raises(Hotdish::Host::NotFound) { Hotdish::LocalHost::GuestAgent.new.exec("nope", ["true"]) }
    end

    it "escapes single quotes so the virsh line stays intact" do
      script = SpecSupport::AgentScript.new
      script.exec_results["bash -lc echo 'hi' && echo \"it's\""] = {0, "hi\n", ""}
      agent, runner = agent_with(script)
      result = agent.exec("web01", ["bash", "-lc", "echo 'hi' && echo \"it's\""])
      result.stdout.should eq("hi\n")
      start = runner.agent_calls.find { |call| call.input.not_nil!.includes?("guest-exec\"") }.not_nil!
      start.input.not_nil!.count('\'').should eq(2)
      start.input.not_nil!.should contain("\\u0027hi\\u0027")
    end

    it "keeps secrets out of argv and passes stdin through the redaction list" do
      script = SpecSupport::AgentScript.new
      agent, runner = agent_with(script)
      agent.exec("web01", ["cat"], input: "super secret")
      runner.calls.each { |call| call.args.join(" ").should_not contain("c3VwZXI") }
    end

    it "wraps agent failures from a malformed status reply" do
      runner = SpecSupport::ScriptedRunner.new
      runner.handle do |_, _, input|
        request = JSON.parse(input.not_nil!.partition("'")[2].rpartition("'")[0]) rescue next
        case request["execute"].as_s
        when "guest-exec"        then SpecSupport::ScriptedRunner.result("virsh # x\n{\"return\":{\"pid\":5}}\nvirsh # quit\n")
        when "guest-exec-status" then SpecSupport::ScriptedRunner.result("virsh # x\n{\"return\":{\"exited\":true,\"out-data\":\"%%%\"}}\nvirsh # quit\n")
        end
      end
      Hotdish::Shell.runner = runner
      expect_raises(Hotdish::Host::Error, /malformed/) { Hotdish::LocalHost::GuestAgent.new.exec("web01", ["x"]) }
    end

    it "rejects an empty argv" do
      agent, _ = agent_with(SpecSupport::AgentScript.new)
      expect_raises(Hotdish::Host::Error) { agent.exec("web01", [] of String) }
    end
  end

  describe "#write_file" do
    it "creates the file, chmods it, then writes the content in chunks" do
      script = SpecSupport::AgentScript.new
      agent, _ = agent_with(script)
      content = "a" * (Hotdish::LocalHost::GuestAgent::CHUNK_BYTES * 2 + 100)
      agent.write_file("web01", "/root/s.sh", content, 0o700)
      script.written["/root/s.sh"].should eq(content)
      script.commands.count("guest-file-write").should eq(3)
      script.commands.first(3).should eq(["guest-file-open", "guest-file-close", "guest-exec"])
      script.exec_argvs.first.should eq(["chmod", "0700", "/root/s.sh"])
    end

    it "writes an empty file" do
      script = SpecSupport::AgentScript.new
      agent, _ = agent_with(script)
      agent.write_file("web01", "/etc/empty", "", 0o644)
      script.written["/etc/empty"].should eq("")
      script.exec_argvs.first.should eq(["chmod", "0644", "/etc/empty"])
    end

    it "keeps binary and multibyte content intact" do
      script = SpecSupport::AgentScript.new
      agent, _ = agent_with(script)
      content = "café ☃\n" * 10
      agent.write_file("web01", "/tmp/x", content)
      script.written["/tmp/x"].should eq(content)
    end

    it "fails when chmod fails" do
      script = SpecSupport::AgentScript.new
      script.exec_results["chmod 0700 /root/s.sh"] = {1, "", "no such file"}
      agent, _ = agent_with(script)
      expect_raises(Hotdish::Host::Error, /chmod/) { agent.write_file("web01", "/root/s.sh", "x", 0o700) }
    end
  end
end
