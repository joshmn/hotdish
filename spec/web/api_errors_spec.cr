require "./support/http"
require "../../src/hotdish/web/controllers/hosts_controller"
require "../../src/hotdish/web/controllers/audit_controller"
require "../../src/hotdish/web/controllers/ssh_keys_controller"
require "../../src/hotdish/web/controllers/monitoring_controller"
require "../../src/hotdish/web/controllers/backups_controller"

describe "unexpected errors on the API" do
  before_each do
    WebHttp.setup
  end

  {
    {"/api/v1/ssh-keys", "ssh_keys"},
    {"/api/v1/audit", "audit_log"},
    {"/api/v1/alerts", "alerts"},
    {"/api/v1/vms/web01/backups", "backups"},
    {"/api/v1/hosts", "vms"},
  }.each do |path, table|
    it "answers #{path} with a JSON 500 when #{table} is unreadable" do
      WebHttp.vm("web01")
      browser = WebBrowser.token
      Hotdish.db.writer.exec("ALTER TABLE #{table} RENAME TO #{table}_gone")
      reply = browser.get(path)
      reply.status.should eq(500)
      reply.headers["Content-Type"].should contain("application/json")
      reply.json["error"].as_s.should contain("check the logs")
    end
  end
end
