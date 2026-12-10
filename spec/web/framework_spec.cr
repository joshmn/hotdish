require "./support/http"

describe "Amber HTTP boundary" do
  before_each do
    WebHttp.setup
  end

  it "reuses a JSON body after the session CSRF check reads it" do
    WebHttp.vm("web01")
    browser = WebBrowser.session
    body = {"_csrf" => browser.csrf, "notes" => "body read once"}.to_json
    reply = browser.post_json("/api/v1/vms/web01/notes", body, with_csrf: false)
    reply.status.should eq(200)
    Hotdish::VMs::Repo.find_by_name!("web01").notes.should eq("body read once")
  end

  it "rejects encoded bodies before any body parser or action runs" do
    WebHttp.vm("web01")
    reply = WebBrowser.token.send("POST", "/api/v1/vms/web01/notes", "not compressed", {
      "Content-Type" => "application/json", "Content-Encoding" => "gzip",
    })
    reply.status.should eq(415)
    reply.headers["Accept-Encoding"].should eq("identity")
    Hotdish::VMs::Repo.find_by_name!("web01").notes.should eq("")
  end

  it "returns a client error when an asset query exceeds parameter limits" do
    query = (0..Amber.settings.params.max_params).map { |index| "p#{index}=1" }.join("&")
    reply = WebBrowser.new.get("/assets/app.css?#{query}")
    reply.status.should eq(400)
    reply.headers["X-Content-Type-Options"].should eq("nosniff")
  end

  it "bounds a JSON document and preserves the payload-too-large response" do
    browser = WebBrowser.token
    limit = Amber.settings.params.max_document_body_bytes
    reply = browser.post_json("/api/v1/vms", %({"notes":"#{"a" * limit}"}))
    reply.status.should eq(413)
    reply.json["error"].as_s.should contain("too large")
  end

  it "reports allowed methods without running an action" do
    reply = WebBrowser.token.send("PUT", "/healthz", nil, {} of String => String)
    reply.status.should eq(405)
    reply.headers["Allow"].should contain("GET")
  end

  it "never dispatches mutation actions for OPTIONS requests" do
    WebHttp.vm("web01")
    browser = WebBrowser.token("read")
    reply = browser.send("OPTIONS", "/api/v1/vms/web01/notes", %({"notes":"not allowed"}), {"Content-Type" => "application/json"})
    reply.status.should eq(405)
    Hotdish::VMs::Repo.find_by_name!("web01").notes.should eq("")
  end

  it "keeps resource identifiers separate from submitted fields and query parameters" do
    first = WebHttp.vm("web01")
    second = WebHttp.vm("web02")
    reply = WebBrowser.token.post_json("/api/v1/vms/web01/notes?name=web02", %({"name":"web02","notes":"first only"}))
    reply.status.should eq(200)
    Hotdish::VMs::Repo.find!(first.id).notes.should eq("first only")
    Hotdish::VMs::Repo.find!(second.id).notes.should eq("")
  end
end
