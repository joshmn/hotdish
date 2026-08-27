require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

private record SnapshotSeen, method : String, path : String, body : JSON::Any?

private SCHEDULE_REPLY = %({"schedule":{"frequency":"weekly","hour":4,"minute":30,"weekday":6,"running_only":true,"keep":3,"max_age_days":0,"max_gb":20},"custom":true,"overrides":{"frequency":"weekly","hour":null,"minute":null,"weekday":6,"running_only":null,"keep":3,"max_age_days":null,"max_gb":null},"defaults":{},"next_at":1796400000,"last_run":{"slot_at":1,"started_at":1,"finished_at":1,"status":"skipped","snapshot":null,"reason":"its server is offline","job_id":null}})

private def with_snapshot_panel(&)
  seen = [] of SnapshotSeen
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end)
    seen << SnapshotSeen.new(context.request.method, context.request.path, raw && !raw.empty? ? JSON.parse(raw) : nil)
    context.response.content_type = "application/json"
    if context.request.path.includes?("defaults")
      context.response.print(%({"defaults":{"frequency":"hourly","hour":2,"minute":15,"weekday":0,"running_only":false,"keep":5,"max_age_days":7,"max_gb":0}}))
    else
      context.response.print(SCHEDULE_REPLY)
    end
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

private def run(argv : Array(String)) : {Int32, String}
  CLISupport.capture { Hotdish::CLI.execute(argv) }
end

describe "hotdish snapshot" do
  it "shows a vm's schedule in plain words" do
    with_snapshot_panel do |seen|
      code, output = run(["snapshot", "schedule", "web01"])
      code.should eq(0)
      seen.map { |request| {request.method, request.path} }.should eq([{"GET", "/api/v1/vms/web01/snapshot-schedule"}])
      output.should contain("web01 has its own snapshot schedule (changed: frequency, weekday, keep)")
      output.should contain("when       every saturday at 04:30, only while running")
      output.should contain("max space  20 GB")
      output.should contain("last run   skipped, its server is offline")
    end
  end

  it "changes only the fields given and keeps the vm's other overrides" do
    with_snapshot_panel do |seen|
      run(["snapshot", "schedule", "web01", "--keep", "5", "--day", "default", "--max-gb", "10"])[0].should eq(0)
      seen.map(&.method).should eq(["GET", "POST"])
      seen.last.path.should eq("/api/v1/vms/web01/snapshot-schedule")
      seen.last.body.not_nil!.as_h.transform_values(&.as_s).should eq({"frequency" => "weekly", "keep" => "5", "max_gb" => "10"})
    end
  end

  it "goes back to the defaults" do
    with_snapshot_panel do |seen|
      run(["snapshot", "schedule", "web01", "--reset"])[0].should eq(0)
      seen.last.path.should eq("/api/v1/vms/web01/snapshot-schedule/reset")
    end
  end

  it "shows and changes the defaults" do
    with_snapshot_panel do |seen|
      code, output = run(["snapshot", "defaults"])
      code.should eq(0)
      output.should contain("when       every hour at 15 past, running or not")
      run(["snapshot", "defaults", "--frequency", "daily", "--day", "fri"])[0].should eq(0)
      seen.last.method.should eq("POST")
      seen.last.body.not_nil!.as_h.transform_values(&.as_s).should eq({"frequency" => "daily", "weekday" => "5"})
    end
  end

  it "refuses bad usage plainly" do
    run(["snapshot"])[0].should eq(2)
    run(["snapshot", "schedule"])[0].should eq(2)
    run(["snapshot", "schedule", "web01", "--day", "someday"])[0].should eq(2)
    run(["snapshot", "schedule", "web01", "--reset", "--keep", "2"])[0].should eq(2)
    run(["snapshot", "defaults", "--reset"])[0].should eq(2)
  end
end
