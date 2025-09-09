require "../spec_helper"
require "../../src/hotdish/realtime/fallback"

describe Hotdish::Realtime::Fallback do
  describe ".decide" do
    it "does not fall back on a clean exit" do
      Hotdish::Realtime::Fallback.decide(0, 2.seconds, "").should be_nil
    end

    it "does not fall back without an exit code" do
      Hotdish::Realtime::Fallback.decide(nil, 2.seconds, "").should be_nil
    end

    it "does not fall back after the first ten seconds" do
      output = "ssh: connect to host 100.64.0.5 port 22: Connection timed out\r\n"
      Hotdish::Realtime::Fallback.decide(255, 11.seconds, output).should be_nil
    end

    it "falls back on a refused connection" do
      output = "ssh: connect to host 100.64.0.5 port 22: Connection refused\r\n"
      Hotdish::Realtime::Fallback.decide(255, 1.second, output).should eq("ssh: connect to host 100.64.0.5 port 22: Connection refused")
    end

    it "falls back on a timeout with a known hosts warning" do
      output = "Warning: Permanently added '100.64.0.5' (ED25519) to the list of known hosts.\r\nssh: connect to host 100.64.0.5 port 22: Connection timed out\r\n"
      Hotdish::Realtime::Fallback.decide(255, 8.seconds, output).should eq("ssh: connect to host 100.64.0.5 port 22: Connection timed out")
    end

    it "falls back on denied authentication" do
      output = "ubuntu@100.64.0.5: Permission denied (publickey).\r\n"
      Hotdish::Realtime::Fallback.decide(255, 2.seconds, output).should_not be_nil
    end

    it "falls back on a changed host key with exit 255" do
      output = "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\r\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\r\nHost key verification failed.\r\n"
      Hotdish::Realtime::Fallback.decide(255, 1.second, output).should eq("Host key verification failed.")
    end

    it "falls back on silent failure" do
      Hotdish::Realtime::Fallback.decide(255, 1.second, "").should eq("ssh exited with code 255")
      Hotdish::Realtime::Fallback.decide(1, 1.second, "").should eq("ssh exited with code 1")
    end

    it "strips terminal escapes before judging output" do
      output = "\e[0mssh: connect to host 100.64.0.5 port 22: No route to host\e[0m\r\n"
      Hotdish::Realtime::Fallback.decide(255, 1.second, output).should eq("ssh: connect to host 100.64.0.5 port 22: No route to host")
    end

    it "does not fall back when the session produced real output" do
      output = "Welcome to Ubuntu 24.04 LTS\r\nubuntu@web01:~$ exit 3\r\nlogout\r\n"
      Hotdish::Realtime::Fallback.decide(3, 5.seconds, output).should be_nil
    end

    it "does not fall back on a short non-255 failure with real output" do
      Hotdish::Realtime::Fallback.decide(2, 5.seconds, "ubuntu@web01:~$ false\r\n").should be_nil
    end
  end
end
