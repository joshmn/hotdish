require "./remote_helper"
require "../../src/hotdish/remote/agent/event_store"

describe "the agent command contract" do
  it "keeps the wire names, timeout, replay and encryption rules for each command" do
    names = File.read_lines("spec/fixtures/remote/commands.tsv").map do |line|
      name, seconds, stored, job, secret = line.split('\t')
      Hotdish::Remote::Protocol.timeout(name).should eq(seconds.to_i.seconds), name
      Hotdish::Remote::Protocol.idempotent_store?(name).should eq(stored == "true"), name
      Hotdish::Remote::Protocol.long?(name).should eq(job == "true"), name
      Hotdish::Remote::Agent::CommandStore.secret?(name).should eq(secret == "true"), name
      name
    end
    routes = %w[agent/dispatcher session].flat_map { |file| File.read_lines("src/hotdish/remote/#{file}.cr") }.compact_map do |line|
      line.match(/^\s*when "(\w+)"/).try(&.[1])
    end
    Hotdish::Remote::Protocol::COMMANDS.keys.sort!.should eq(names)
    routes.sort!.should eq(names)
  end

  it "keeps the event name when a command shares a job kind" do
    aliases = {"import_domain" => "import", "provision_iso" => "provision", "restore_urls" => "restore", "restore_chain" => "restore"}
    Hotdish::Remote::Protocol::LONG.each do |name|
      Hotdish::Remote::Protocol.job_kind(name).should eq(aliases.fetch(name, name))
    end
  end

  it "preserves the defaults for a command from a newer release" do
    Hotdish::Remote::Protocol.timeout("future_command").should eq(30.seconds)
    Hotdish::Remote::Protocol.idempotent_store?("future_command").should be_true
    Hotdish::Remote::Protocol.long?("future_command").should be_false
    Hotdish::Remote::Agent::CommandStore.secret?("future_command").should be_false
  end
end
