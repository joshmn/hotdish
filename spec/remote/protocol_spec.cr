require "./remote_helper"

describe Hotdish::Remote::Protocol do
  it "round-trips every frame type" do
    frames = [
      Hotdish::Remote::Protocol::Hello.new("0.1.0", 2_i64, "rack", 9_i64, "arm64", 3_i64),
      Hotdish::Remote::Protocol.request("power", {name: "web01", action: Hotdish::HostTypes::PowerAction::Start}, "abc"),
      Hotdish::Remote::Protocol::Response.new("abc", JSON.parse(%({"ok":true}))),
      Hotdish::Remote::Protocol::ErrorFrame.new("not_found", "nope", "abc"),
      Hotdish::Remote::Protocol.event(4_i64, "alert", {op: "fire"}),
      Hotdish::Remote::Protocol::Ack.new(4_i64),
      Hotdish::Remote::Protocol::Ping.new(100_i64),
      Hotdish::Remote::Protocol::Pong.new(100_i64),
    ] of Hotdish::Remote::Protocol::Frame
    frames.each do |frame|
      parsed = Hotdish::Remote::Protocol.parse(frame.to_json)
      parsed.should eq(frame)
    end
  end

  it "keeps the hello fields" do
    hello = Hotdish::Remote::Protocol.parse(Hotdish::Remote::Protocol::Hello.new("0.2.0", 3_i64, "rack", 11_i64).to_json).as(Hotdish::Remote::Protocol::Hello)
    hello.version.should eq("0.2.0")
    hello.host_id.should eq(3)
    hello.last_acked_seq.should eq(11)
    hello.host_name.should eq("rack")
  end

  it "rejects garbage" do
    expect_raises(Hotdish::Remote::ProtocolError) { Hotdish::Remote::Protocol.parse("not json") }
    expect_raises(Hotdish::Remote::ProtocolError) { Hotdish::Remote::Protocol.parse(%({"type":"wat"})) }
    expect_raises(Hotdish::Remote::ProtocolError) { Hotdish::Remote::Protocol.parse(%([1,2])) }
    expect_raises(Hotdish::Remote::ProtocolError) { Hotdish::Remote::Protocol.parse(%({"type":"req"})) }
  end

  it "carries host types through params" do
    params = Hotdish::Remote::Protocol::Params::Power.new(name: "web01", action: Hotdish::HostTypes::PowerAction::ForceOff)
    request = Hotdish::Remote::Protocol.request("power", params)
    back = Hotdish::Remote::Protocol::Params::Power.from_json(request.params.to_json)
    back[:action].should eq(Hotdish::HostTypes::PowerAction::ForceOff)
  end

  it "knows which methods are long and which skip the command store" do
    Hotdish::Remote::Protocol.long?("backup").should be_true
    Hotdish::Remote::Protocol.long?("power").should be_false
    Hotdish::Remote::Protocol.idempotent_store?("host_stats").should be_false
    Hotdish::Remote::Protocol.idempotent_store?("power").should be_true
    Hotdish::Remote::Protocol.idempotent_store?("list_snapshots").should be_false
    %w(harden harden_with set_tailscale_ssh set_panel_url install_panel remove_panel).each { |method| Hotdish::Remote::Protocol.idempotent_store?(method).should be_true }
    %w(create_snapshot revert_snapshot delete_snapshot delete_all_snapshots).each { |method| Hotdish::Remote::Protocol.idempotent_store?(method).should be_true }
    %w(revert_snapshot delete_snapshot delete_all_snapshots).each { |method| Hotdish::Remote::Protocol.long?(method).should be_true }
    Hotdish::Remote::Protocol.long?("create_snapshot").should be_false
    Hotdish::Remote::Protocol.long?("list_snapshots").should be_false
  end

  it "compares versions" do
    Hotdish::Remote.version_at_least?("0.1.0", "0.1.0").should be_true
    Hotdish::Remote.version_at_least?("0.0.9", "0.1.0").should be_false
    Hotdish::Remote.version_at_least?("v1.2.0-beta", "0.9.9").should be_true
    Hotdish::Remote.version_at_least?("0.10.0", "0.9.0").should be_true
  end
end

describe "build ids" do
  it "flags an agent on the panel's version but another build" do
    Hotdish::Remote.different_build?("0.1.55", "abc1234", "0.1.55", "def5678").should be_true
    Hotdish::Remote.different_build?("0.1.55", "abc1234", "0.1.55", "abc1234").should be_false
    Hotdish::Remote.different_build?("0.1.54", "abc1234", "0.1.55", "def5678").should be_false
    Hotdish::Remote.different_build?("0.1.55", nil, "0.1.55", "def5678").should be_false
    Hotdish::Remote.different_build?("0.1.55", "abc1234", "0.1.55", "").should be_false
  end

  it "reads an old hello without a build and shows the version with its build" do
    hello = Hotdish::Remote::Protocol::Hello.from_json(%({"version":"0.1.50","host_id":2,"host_name":"rack","last_acked_seq":0}))
    hello.build.should eq("")
    Hotdish.version_text("0.1.55", "abc1234").should eq("0.1.55 (abc1234)")
    Hotdish.version_text("0.1.55", "").should eq("0.1.55")
  end

  it "gives self_upgrade longer than the panel source and the github fallback can take together" do
    Hotdish::Remote::Protocol.timeout("self_upgrade").should be > Hotdish::Remote::Agent::Upgrade::DEADLINE * 2
  end
end
