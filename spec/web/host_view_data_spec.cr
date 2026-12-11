require "./support/http"

private def host_view_page(tab : String = "overview") : Hotdish::Web::Presenters::HostPage
  WebHttp.setup
  row = Hotdish::Web::Presenters::HostInventory.rows.first
  Hotdish::Web::Presenters::HostPage.new(row, tab)
end

describe Hotdish::Web::Presenters::HostDetails do
  it "groups charts and prepares typed hardening choices before rendering" do
    page = host_view_page("charts")
    page.charts = [
      Hotdish::Web::Presenters::ChartSpec.new("CPU", "percent", "[]"),
      Hotdish::Web::Presenters::ChartSpec.new("Temperatures", "celsius", "[]"),
      Hotdish::Web::Presenters::ChartSpec.new("CPU sensors", "celsius", "[]", detail: true),
    ]
    page.overrides = {"ssh_listen" => "closed"}
    page.panel_values = Hotdish::HostHardening::Policy.defaults
    details = Hotdish::Web::Presenters::HostDetails.new(page)
    details.headline_charts.map(&.title).should eq(["CPU"])
    details.temperature_charts.map(&.title).should eq(["Temperatures"])
    details.detail_charts.map(&.title).should eq(["CPU sensors"])
    ssh = details.choices.find! { |choice| choice.key == "ssh_listen" }
    ssh.current.should eq("closed")
    ssh.options.should contain({"closed", "Nowhere, SSH is closed"})
    page.charts.size.should eq(3)
  end

  it "keeps header hardware and CPU defaults consistent for the prepared page" do
    page = host_view_page("settings")
    hardware = Hotdish::HostTypes::Hardware.new(cpu_model: "Intel(R) Xeon(R) Gold 6338 CPU @ 2.00GHz", threads: 128)
    page.hardware = Hotdish::Web::Presenters::HardwarePresenter::Report.new(hardware, 123_i64)
    Hotdish::Settings.set("vm.cpu_mode", "host-model")
    details = Hotdish::Web::Presenters::HostDetails.new(page)
    details.hardware_text.not_nil!.should contain("6338")
    before = details.cpu_default
    Hotdish::Settings.set("vm.cpu_mode", "host-passthrough")
    details.cpu_default.should eq(before)
    details.hardware_fields.find! { |field| field[0] == "CPU" }[1].not_nil!.should contain("6338")
  end
end

describe Hotdish::Web::Presenters::TerminalPage do
  it "prepares recording retention from one settings snapshot" do
    WebHttp.setup
    Hotdish::Settings.set("terminal.recording_retention_days", "7")
    terminal = Hotdish::Web::Presenters::TerminalPage.load
    Hotdish::Settings.set("terminal.recording_retention_days", "30")
    terminal.retention_days.should eq(7)
    terminal.kept_until(100_i64).should eq(100_i64 + 7_i64 * 86400)
  end
end
