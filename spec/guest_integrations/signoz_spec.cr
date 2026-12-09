require "../spec_helper"
require "../../src/hotdish/guest_integrations"
require "yaml"

describe Hotdish::GuestIntegrations::Signoz::Config do
  it "keeps labels and credentials as YAML scalars when they contain quotes and newlines" do
    name = "web\"01\nsecond line"
    host = "rack: \"west\""
    key = "key\"\nwith: punctuation"
    yaml = YAML.parse(Hotdish::GuestIntegrations::Signoz::Config.build(name, "uuid-1", host, "https://ingest.example.test:443", key))
    attributes = yaml["processors"]["resource"]["attributes"].as_a.to_h { |entry| {entry["key"].as_s, entry["value"].as_s} }
    attributes.should eq({"host.name" => name, "host.id" => "uuid-1", "hotdish.vm" => name, "hotdish.host" => host})
    yaml["exporters"]["otlphttp"]["headers"]["signoz-ingestion-key"].as_s.should eq(key)
    yaml["receivers"]["otlp"]["protocols"]["grpc"]["endpoint"].as_s.should eq("127.0.0.1:4317")
    yaml["receivers"]["otlp"]["protocols"]["http"]["endpoint"].as_s.should eq("127.0.0.1:4318")
  end

  it "omits missing identity and authentication without changing the telemetry pipelines" do
    yaml = YAML.parse(Hotdish::GuestIntegrations::Signoz::Config.build("web01", nil, "local", "http://collector:4318", nil))
    yaml["processors"]["resource"]["attributes"].as_a.map { |entry| entry["key"].as_s }.should eq(["host.name", "hotdish.vm", "hotdish.host"])
    yaml["exporters"]["otlphttp"]["headers"]?.should be_nil
    yaml["service"]["pipelines"].as_h.keys.map(&.as_s).should eq(["metrics", "traces", "logs"])
    yaml["service"]["pipelines"]["logs"]["receivers"].as_a.map(&.as_s).should eq(["otlp", "journald"])
  end
end

describe Hotdish::GuestIntegrations::Signoz::Scripts do
  it "provides parseable installer and removal scripts with the owned configuration path" do
    [Hotdish::GuestIntegrations::Signoz::Scripts::INSTALL, Hotdish::GuestIntegrations::Signoz::Scripts::REMOVE].each do |script|
      Process.run("bash", ["-n", "-c", script]).success?.should be_true
      script.should contain(Hotdish::GuestIntegrations::Signoz::CONFIG)
    end
    Hotdish::GuestIntegrations::Signoz.new.install_script.should eq(Hotdish::GuestIntegrations::Signoz::Scripts::INSTALL)
    Hotdish::GuestIntegrations::Signoz.new.remove_script.should eq(Hotdish::GuestIntegrations::Signoz::Scripts::REMOVE)
  end
end
