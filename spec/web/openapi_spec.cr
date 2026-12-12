require "../spec_helper"
require "./support/http"
require "../../script/openapi/routes"

describe Hotdish::Web::Api::Routes do
  it "documents exactly the registered v1 methods, paths and path parameters" do
    output = Path[SpecSupport.tmpdir] / "openapi.yaml"
    Hotdish::Web::Api::Routes.new.generate(output)
    doc = YAML.parse(File.read(output))
    doc["openapi"].as_s.should eq("3.0.1")
    doc["components"]["securitySchemes"]["bearer"]["scheme"].as_s.should eq("bearer")
    doc["components"]["securitySchemes"]["session"]["name"].as_s.should eq(Hotdish::Web::SESSION_COOKIE)

    download = WebBrowser.session.get("/system/tokens/openapi.json")
    download.status.should eq(200)
    download.headers["Content-Type"].should start_with("application/json")
    download.headers["Cache-Control"].should eq("no-store")
    download.json.should eq(JSON.parse(doc.to_json))

    expected = Amber::Server.router.list_of_drawn_routes.compact_map do |route|
      path = route.scope.to_s + route.resource
      next unless path.starts_with?("/api/v1/")
      template = path.split('/').map { |part| part.starts_with?(':') ? "{#{part.lchop(':')}}" : part }.join('/')
      "#{route.verb} #{template}"
    end
    paths = doc["paths"]
    ids = Set(String).new
    actual = [] of String
    paths.as_h.each do |template, methods|
      names = template.as_s.scan(/\{(\w+)\}/).map(&.[1])
      methods.as_h.each do |verb, operation|
        actual << "#{verb.as_s.upcase} #{template.as_s}"
        ids.add?(operation["operationId"].as_s).should be_true
        params = operation["parameters"]?.try(&.as_a) || [] of YAML::Any
        params.select { |param| param["in"].as_s == "path" && param["required"].as_bool }.map(&.["name"].as_s).sort!.should eq(names.sort)
        if media = operation["requestBody"]?.try(&.["content"]["application/json"]?)
          sample = media["example"].as_h
          properties = media["schema"]["properties"].as_h
          sample.keys.each { |name| properties.has_key?(name).should be_true }
          media["schema"]["required"]?.try &.as_a.each { |name| sample.has_key?(name).should be_true }
        end
        if verb.as_s == "head"
          operation["responses"].as_h.each_value(&.["content"]?.should(be_nil))
        end
      end
    end
    actual.sort.should eq(expected.sort)

    creation = paths["/api/v1/vms"]["post"]
    creation["responses"]["201"]["content"]["application/json"]["schema"]["properties"]["job_id"]["type"].as_s.should eq("integer")
    creation["requestBody"]["content"]["application/json"]["schema"]["required"].as_a.map(&.as_s).should contain("name")
    upload = paths["/api/v1/isos/{iso_id}/upload"]["put"]
    upload["requestBody"]["content"]["application/octet-stream"]["schema"]["format"].as_s.should eq("binary")
    upload["parameters"].as_a.find! { |param| param["name"].as_s == "offset" }["required"].as_bool.should be_true
  end
end

describe "API reference" do
  it "links to the reference from API tokens and serves the examples locally" do
    browser = WebBrowser.session
    tokens = browser.get("/system/tokens")
    tokens.body.should contain(%(href="/system/tokens/reference"))
    tokens.body.should contain("Authorization: Bearer $HOTDISH_TOKEN")
    page = browser.get("/system/tokens/reference")
    page.status.should eq(200)
    page.body.should contain("Search endpoints")
    page.body.should contain("<option>Ruby</option>")
    page.body.should contain(%(value="JavaScript"))
    page.body.should contain(%(href="/system/tokens/openapi.json"))
    page.body.should contain("/assets/js/api_reference.js")
    browser.get("/assets/js/api_reference.js").status.should eq(200)
  end

  it "requires a signed-in session for both the page and the OpenAPI download" do
    token = WebBrowser.token
    ["/system/tokens/reference", "/system/tokens/openapi.json"].each do |path|
      WebBrowser.new.get(path).location.should eq("/login")
      token.get(path).status.should eq(403)
    end
  end
end
