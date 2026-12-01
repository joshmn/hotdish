require "./support/http"
require "../../src/hotdish/web/routes/ssh_keys"

Hotdish::Web::Routes::SSHKeys.draw

describe "library and network pages over HTTP" do
  before_each do
    WebHttp.setup
  end

  it "shows the library tabs and the primary action on scripts and keys" do
    browser = WebBrowser.session
    scripts = browser.get("/scripts").body
    scripts.should contain(%(aria-label="Library sections"))
    scripts.should contain(%(href="/scripts/new"))
    keys = browser.get("/system/ssh-keys").body
    keys.should contain(%(aria-label="Library sections"))
    keys.should contain(%(data-bs-target="#add_key"))
    keys.should contain(%(action="/system/ssh-keys"))
  end

  it "keeps the add key form open after an error" do
    reply = WebBrowser.session.post("/system/ssh-keys", {"name" => "", "public_key" => ""})
    reply.status.should eq(422)
    reply.body.should contain(%(class="collapse mb-4 show" id="add_key"))
  end

  it "shows the network tabs and the add subnet button" do
    html = WebBrowser.session.get("/system/network").body
    html.should contain(%(aria-label="Network sections"))
    html.should contain(%(data-bs-target="#add_subnet"))
  end
end
