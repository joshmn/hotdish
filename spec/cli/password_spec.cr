require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

private alias A = Hotdish::CLI::Args

private record PasswordSeen, path : String, body : JSON::Any?

private def with_password_panel(reply : String, &)
  seen = [] of PasswordSeen
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end)
    seen << PasswordSeen.new(context.request.path, raw && !raw.empty? ? JSON.parse(raw) : nil)
    context.response.content_type = "application/json"
    context.response.print(reply)
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  ENV["HOTDISH_URL"] = "http://127.0.0.1:#{address.port}"
  ENV["HOTDISH_TOKEN"] = "tok"
  begin
    yield seen
  ensure
    ENV.delete("HOTDISH_URL")
    ENV.delete("HOTDISH_TOKEN")
    server.close
  end
end

private def with_stdin(text : String, &)
  path = File.join(SpecSupport.tmpdir, "stdin")
  File.write(path, text)
  saved = IO::FileDescriptor.new(LibCapture.dup(0))
  File.open(path) do |file|
    STDIN.reopen(file)
    begin
      yield
    ensure
      STDIN.reopen(saved)
      saved.close
    end
  end
end

describe "cli vm passwords" do
  before_each { Hotdish::VMs::Password.rounds = 1000 }
  after_each { Hotdish::VMs::Password.rounds = Hotdish::VMs::Password::ROUNDS }

  it "parses the password flags on create and refuses mixing them" do
    A.vm_create(["web01"]).password.should be_nil
    A.vm_create(["web01", "--generate-password"]).password.should eq("generate")
    A.vm_create(["web01", "--password-prompt", "--ssh-password"]).ssh_password.should be_true
    A.vm_create(["web01", "--password-stdin"]).password.should eq("stdin")
    A.vm_create(["web01", "--password-hash-stdin"]).password.should eq("hash-stdin")
    expect_raises(Hotdish::CLI::UsageError, /give the password one way only/) { A.vm_create(["web01", "--password-stdin", "--generate-password"]) }
    expect_raises(Hotdish::CLI::UsageError, /--ssh-password needs a password/) { A.vm_create(["web01", "--ssh-password"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_create(["web01", "--password", "hunter2"]) }
  end

  it "parses vm password, asking on the terminal by default" do
    A.vm_password(["web01"]).source.should eq("prompt")
    A.vm_password(["web01", "--remove"]).source.should eq("remove")
    A.vm_password(["web01", "--generate-password", "--json"]).json.should be_true
    expect_raises(Hotdish::CLI::UsageError, /give the password one way only/) { A.vm_password(["web01", "--remove", "--generate-password"]) }
    expect_raises(Hotdish::CLI::UsageError) { A.vm_password([] of String) }
  end

  it "hashes a password from stdin before it leaves the machine" do
    with_password_panel(%({"job_id": 9, "vm": {}})) do |seen|
      code = 0
      with_stdin("from stdin please\n") do
        code = CLISupport.capture { Hotdish::CLI.execute(["vm", "create", "web01", "--password-stdin", "--ssh-password"]) }[0]
      end
      code.should eq(0)
      body = seen.last.body.not_nil!
      body["password"]?.should be_nil
      hash = body["password_hash"].as_s
      Hotdish::VMs::Password.crypt("from stdin please", hash).should eq(hash)
      body["ssh_password"].as_bool.should be_true
      body.to_json.should_not contain("from stdin please")
    end
  end

  it "prints a generated password once" do
    with_password_panel(%({"job_id": 9, "vm": {}, "password": "abcde-fghij-kmnpq-rstuv"})) do |seen|
      code, output = CLISupport.capture { Hotdish::CLI.execute(["vm", "create", "web01", "--generate-password"]) }
      code.should eq(0)
      seen.last.body.not_nil!["generate_password"].as_bool.should be_true
      output.should contain("password for web01: abcde-fghij-kmnpq-rstuv")
      output.should contain("hot dish only shows it once")
    end
  end

  it "resets and removes through the password endpoints" do
    with_password_panel(%({"ok": true, "password": "abcde-fghij-kmnpq-rstuv"})) do |seen|
      code, output = CLISupport.capture { Hotdish::CLI.execute(["vm", "password", "web01", "--generate-password"]) }
      code.should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/password")
      output.should contain("new password for web01: abcde-fghij-kmnpq-rstuv")
    end
    with_password_panel(%({"ok": true})) do |seen|
      code, output = CLISupport.capture { Hotdish::CLI.execute(["vm", "password", "web01", "--remove"]) }
      code.should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/password/remove")
      output.should contain("removed the password on web01")
    end
  end

  it "checks a short password locally" do
    with_password_panel(%({"ok": true})) do |seen|
      code = 0
      with_stdin("short\n") do
        code = Hotdish::CLI.execute(["vm", "password", "web01", "--password-stdin"])
      end
      code.should eq(1)
      seen.should be_empty
    end
  end
end
