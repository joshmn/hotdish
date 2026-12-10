require "./support/all"
require "./support/query_tracking"

module WebSpec
  def self.render_application_layout(application_layout : Hotdish::Web::Presenters::ApplicationLayout, context : HTTP::Server::Context) : String
    title = "Dashboard"
    nav = "dashboard"
    content = "<p>Prepared content</p>"
    io = IO::Memory.new
    without_queries { ECR.embed "src/views/layouts/application.ecr", io }
    io.to_s
  end

  def self.render_public_layout(public_layout : Hotdish::Web::Presenters::PublicLayout, context : HTTP::Server::Context) : String
    title = "Sign in"
    content = "<p>Prepared content</p>"
    io = IO::Memory.new
    without_queries { ECR.embed "src/views/layouts/bare.ecr", io }
    io.to_s
  end
end

describe Hotdish::Web::Presenters::ApplicationLayout do
  it "renders prepared badges and escaped flashes without querying or consuming cookies" do
    context = WebSpec.env
    Hotdish::Monitoring::Alerts.fire("host_disk", "host:1", "Disk is at 91%", 1_i64)
    Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor) VALUES (1, 'backup', 'waiting', 'spec')")
    Hotdish::Web.add_flash(context, "error", WebSpec::XSS)
    layout = Hotdish::Web::Presenters::ApplicationLayout.load(context)
    context.response.cookies.clear
    Hotdish.db.writer.exec("UPDATE alerts SET status = 'resolved'")
    Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded'")
    html = WebSpec.render_application_layout(layout, context)
    html.should contain("1 alert firing")
    html.should contain("1 job running")
    html.should contain(HTML.escape(WebSpec::XSS))
    html.should contain("You haven't saved your backup key")
    context.response.cookies.should be_empty
  end

  it "hides the key warning on its own page and after confirmation" do
    context = WebSpec.env
    context = WebSpec.env("/backups/key")
    Hotdish::Web::Presenters::ApplicationLayout.load(context).backup_key_warning.should be_false
    context = WebSpec.env
    Hotdish::Settings.set("backup.age_key_confirmed", "true")
    Hotdish::Web::Presenters::ApplicationLayout.load(context).backup_key_warning.should be_false
  end
end

describe Hotdish::Web::Presenters::PublicLayout do
  it "renders prepared flashes without touching the database or response cookies" do
    context = WebSpec.env
    Hotdish::Web.add_flash(context, "error", WebSpec::XSS)
    layout = Hotdish::Web::Presenters::PublicLayout.load(context)
    context.response.cookies.clear
    WebSpec.render_public_layout(layout, context).should contain(HTML.escape(WebSpec::XSS))
    context.response.cookies.should be_empty
  end
end
