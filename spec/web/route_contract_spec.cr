require "./support/http"

describe "public route contract" do
  it "resolves every existing method and path to its intended route" do
    contracts = JSON.parse(File.read("spec/fixtures/web/route_contract.json")).as_a
    contracts.each do |contract|
      method = contract["method"].as_s
      pattern = contract["path"].as_s
      path = pattern.gsub(/:[a-z_]+/, "contract-resource")
      if method == "WS" && pattern == "/ws"
        Amber::Server.router.socket_route_defined?(HTTP::Request.new("GET", path)).should be_true
      else
        verb = method == "WS" ? "GET" : method
        match = Amber::Server.router.match(verb, path)
        match.found?.should be_true, "#{method} #{pattern} is missing"
        match.payload.try(&.resource).should eq(pattern), "#{method} #{pattern} is shadowed"
      end
    end
  end
end
