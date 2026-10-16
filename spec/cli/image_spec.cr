require "../spec_helper"
require "../../src/hotdish"
require "./support/capture"

record ImageSeen, method : String, path : String, body : String

private def with_image_panel(&)
  seen = [] of ImageSeen
  server = HTTP::Server.new do |context|
    raw = context.request.body.try(&.gets_to_end) || ""
    seen << ImageSeen.new(context.request.method, context.request.path, raw)
    context.response.content_type = "application/json"
    case context.request.path
    when "/api/v1/images"
      context.response.print(%({"default":"ubuntu-24.04","systems":[{"id":"ubuntu-24.04","label":"Ubuntu 24.04 LTS","username":"ubuntu","arches":["amd64","arm64"],"enabled":true,"default":true},{"id":"rocky-9","label":"Rocky Linux 9","username":"rocky","arches":["amd64"],"enabled":false,"default":false}],"custom":[{"id":"custom-golden","name":"Golden","arch":"amd64","behaves_like":"rhel","enabled":true,"used_by":["web01"],"url":"https://images.example.com/g.qcow2"}]}))
    when "/api/v1/hosts/pv1/images"
      context.response.print(%({"host":"pv1","arch":"amd64","error":null,"images":[{"file":"noble.img","os_id":"ubuntu-24.04","label":"Ubuntu 24.04 LTS","state":"downloaded","size_bytes":629145600,"downloaded_at":1764000000,"used_by":["web01"]}]}))
    when "/api/v1/os/rocky-9/disable"
      context.response.print(%({"system":{"id":"rocky-9","label":"Rocky Linux 9"}}))
    when "/api/v1/images/custom"
      context.response.status_code = 201
      context.response.print(%({"image":{"id":"custom-golden","name":"Golden"}}))
    else
      context.response.status_code = 202
      context.response.print(%({"job_id":12,"ok":true}))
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

private def run_cli(argv : Array(String)) : {Int32, String}
  CLISupport.capture { Hotdish::CLI.execute(argv) }
end

describe "hotdish os and image" do
  it "lists every system with --all and turns one off" do
    with_image_panel do |seen|
      code, output = run_cli(["os", "list", "--all"])
      code.should eq(0)
      output.should contain("rocky-9")
      output.should contain("off")
      code, output = run_cli(["os", "disable", "rocky-9"])
      code.should eq(0)
      output.should contain("Rocky Linux 9 is off and hidden from new vms")
      seen.last.method.should eq("POST")
      seen.last.path.should eq("/api/v1/os/rocky-9/disable")
    end
  end

  it "lists a server's images and starts a download" do
    with_image_panel do |seen|
      code, output = run_cli(["image", "list", "--host", "pv1"])
      code.should eq(0)
      output.should contain("noble.img")
      output.should contain("0.59 GB")
      code, output = run_cli(["image", "download", "debian-12", "--host", "pv1"])
      code.should eq(0)
      output.should contain("job 12")
      seen.last.path.should eq("/api/v1/hosts/pv1/images/download")
      JSON.parse(seen.last.body)["os"].as_s.should eq("debian-12")
      run_cli(["image", "delete", "noble.img", "--host", "pv1", "--yes"])[0].should eq(0)
      seen.last.path.should eq("/api/v1/hosts/pv1/images/delete")
      JSON.parse(seen.last.body)["file"].as_s.should eq("noble.img")
    end
  end

  it "adds a custom image with its checksum and family" do
    with_image_panel do |seen|
      code, output = run_cli(["image", "custom", "add", "Golden", "https://images.example.com/g.qcow2", "--checksum", "a" * 64, "--like", "rhel"])
      code.should eq(0)
      output.should contain("added Golden with id custom-golden")
      body = JSON.parse(seen.last.body)
      body["behaves_like"].as_s.should eq("rhel")
      body["arch"].as_s.should eq("amd64")
      run_cli(["image", "custom", "add", "Golden", "https://images.example.com/g.qcow2", "--like", "rhel"])[0].should eq(2)
      code, output = run_cli(["image", "custom", "list"])
      code.should eq(0)
      output.should contain("custom-golden")
    end
  end

  it "needs a server for image commands" do
    with_image_panel do |_seen|
      run_cli(["image", "list"])[0].should eq(2)
    end
  end
end
