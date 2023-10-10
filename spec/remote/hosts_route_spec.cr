require "./remote_helper"
require "kemal"
require "../../src/hotdish/web/helpers"
require "../../src/hotdish/web/routes/hosts"

describe Hotdish::Web::Routes::Hosts do
  it "lists hosts with vm counts and connection state for the JSON api" do
    id = SpecSupport.add_remote_host("rack", "ff" * 32, "online")
    Hotdish.db.writer.exec("UPDATE hosts SET agent_version = '0.0.1', behind_events = 5 WHERE id = ?", id)
    rows = Hotdish::Web::Routes::Hosts.rows
    rows.map(&.name).should eq(["local", "rack"])
    rack = rows.last
    rack.outdated?.should be_true
    rack.vm_count.should eq(0)
    rack.connected.should be_false
    rack.to_json_hash[:behind_events].should eq(5)
    rows.first.local?.should be_true
  end

  it "deletes a host with its history but not the local host data" do
    id = SpecSupport.add_remote_host("rack")
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, actor) VALUES (?, 'backup', 'x')", id)
    Hotdish.db.writer.exec("INSERT INTO metrics_1m (host_id, subject, metric, ts, avg, max) VALUES (?, 'host', 'cpu', 1, 1, 1)", id)
    Hotdish.db.writer.exec("INSERT INTO subnets (host_id, cidr, gateway, dns) VALUES (?, '10.0.0.0/24', '10.0.0.1', '[]')", id)
    Hotdish::Web::Routes::Hosts.delete_host(id)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts WHERE id = ?", id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM jobs WHERE host_id = ?", id, as: Int64).should eq(0)
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM hosts", as: Int64).should eq(1)
  end
end

def host_context(headers : HTTP::Headers = HTTP::Headers{"Host" => "panel.tailnet.ts.net"}) : HTTP::Server::Context
  request = HTTP::Request.new("GET", "/hosts", headers)
  response = HTTP::Server::Response.new(IO::Memory.new)
  context = HTTP::Server::Context.new(request, response)
  context.current_user = Hotdish::Web::CurrentUser.new(1_i64, "josh", nil, "csrf-token", true)
  context
end

describe "hosts page" do
  it "renders the list with the add form and a remove confirmation per remote host" do
    SpecSupport.add_remote_host("rack", "aa" * 32, "online")
    html = Hotdish::Web::Routes::Hosts.page(host_context)
    html.should contain("Hosts")
    html.should contain("rack")
    html.should contain("/hosts/2/remove")
    html.should contain("csrf-token")
    html.should_not contain("hotdish agent enroll")
  end

  it "shows the exact enroll command once, built from the request host and listen port" do
    SpecSupport.remote_paths
    SpecSupport.real_shell
    token = Hotdish::Remote::Enrollment.create_token("shelf", Hotdish::Audit::Actor.system)
    html = Hotdish::Web::Routes::Hosts.page(host_context, nil, "", token, "shelf")
    html.should contain("hotdish agent enroll #{token} --panel https://panel.tailnet.ts.net:8041")
  end

  it "escapes names" do
    SpecSupport.add_remote_host("<b>x</b>", nil)
    Hotdish::Web::Routes::Hosts.page(host_context).should_not contain("<b>x</b>")
  end

  it "refuses removal of the local host, a wrong confirmation and a host with VMs" do
    remote = Hotdish::Web::Routes::Hosts::Row.new(2_i64, "rack", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 0_i64, false, false, false, "")
    local = Hotdish::Web::Routes::Hosts::Row.new(1_i64, "local", "local", "online", nil, nil, nil, 0_i64, 3_i64, false, false, false, "")
    busy = Hotdish::Web::Routes::Hosts::Row.new(3_i64, "shelf", "remote", "online", "0.1.0", "amd64", nil, 0_i64, 2_i64, false, false, false, "")
    Hotdish::Web::Routes::Hosts.removal_error(local, "local").not_nil!.should contain("local host")
    Hotdish::Web::Routes::Hosts.removal_error(remote, "nope").not_nil!.should contain("Type rack")
    Hotdish::Web::Routes::Hosts.removal_error(busy, "shelf").not_nil!.should contain("2 VMs")
    Hotdish::Web::Routes::Hosts.removal_error(remote, "rack").should be_nil
  end
end
