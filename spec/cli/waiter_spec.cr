require "../spec_helper"
require "../../src/hotdish/cli/waiter"

private def with_jobs(responses : Array({Int32, String}), &)
  index = 0
  server = HTTP::Server.new do |context|
    status, body = responses[Math.min(index, responses.size - 1)]
    index += 1
    context.response.status_code = status
    context.response.content_type = "application/json"
    context.response.print(body)
  end
  address = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  Fiber.yield
  begin
    yield Hotdish::CLI::Client.new("http://127.0.0.1:#{address.port}", "tok")
  ensure
    server.close
  end
end

describe Hotdish::CLI::Waiter do
  it "finishes when the job succeeds and keeps the final job" do
    with_jobs([{200, %({"job":{"id":4,"status":"running","phase":"copying","percent":10}})}, {200, %({"job":{"id":4,"status":"succeeded"}})}]) do |client|
      output = IO::Memory.new
      waiter = Hotdish::CLI::Waiter.new(client, 4_i64, output, false, 10.milliseconds)
      waiter.run.should be_true
      waiter.job.as(JSON::Any)["status"].as_s.should eq("succeeded")
      output.to_s.should contain("job 4 succeeded")
    end
  end

  it "gives up with a plain message when the panel keeps answering 404" do
    with_jobs([{404, %({"error":"no such job"})}]) do |client|
      waiter = Hotdish::CLI::Waiter.new(client, 4_i64, IO::Memory.new, false, 5.milliseconds)
      expect_raises(Hotdish::CLI::Failure, /giving up after 10 tries/) { waiter.run }
    end
  end
end
