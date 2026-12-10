require "../auth/route_support"
require "../../src/hotdish/vms/created_with"

private def backups_form(browser : RouteBrowser, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  card = Hotdish::Web::Forms::DefaultsForm.find_card("backups").not_nil!
  form = {"_csrf" => browser.csrf}
  form.merge!(Hotdish::Web::Forms::SettingsForm.current_values(card.fields))
  form.merge(extra)
end

describe "backup defaults on the Defaults page" do
  it "shows the schedule, keep, age and space settings with blanks for no limit" do
    browser = signed_in_browser
    page = browser.get("/system/defaults/backups").body
    ["Back up", "Day of the week", "Time", "Keep daily backups", "Keep weekly backups", "Keep monthly backups", "Delete backups older than (days)", "Most backup space per VM (GB)", "Take a full backup every (days)", "Warn when all backups pass (GB)"].each do |label|
      page.should contain(label)
    end
    page.should contain(%(<option value="daily" selected>Every day</option>))
    page.should contain(%(<option value="3" selected>03:00</option>))
    page.should contain(%(placeholder="No limit"))
    page.should contain(%(placeholder="No warning"))
    browser.get("/system/defaults").body.should contain("Daily at 03:00")
  end

  it "saves new defaults, takes blank as no limit and refuses bad numbers" do
    browser = signed_in_browser
    form = backups_form(browser, {"backup.frequency" => "weekly", "backup.weekday" => "6", "backup.hour" => "22", "backup.keep_monthly" => "12", "backup.max_age_days" => "400", "backup.max_size_gb" => "", "backup.warn_total_gb" => "2000"})
    browser.post("/system/defaults/backups", form).status.should eq(302)
    Hotdish::Settings.string("backup.frequency").should eq("weekly")
    Hotdish::Settings.int("backup.hour").should eq(22)
    Hotdish::Settings.int("backup.keep_monthly").should eq(12)
    Hotdish::Backups::ScheduleDefaults.max_age_days.should eq(400)
    Hotdish::Backups::ScheduleDefaults.max_size_gb.should be_nil
    Hotdish::Backups::ScheduleDefaults.warn_total_gb.should eq(2000)
    browser.post("/system/defaults/backups", backups_form(browser, {"backup.max_age_days" => ""})).status.should eq(302)
    Hotdish::Backups::ScheduleDefaults.max_age_days.should be_nil
    reply = browser.post("/system/defaults/backups", backups_form(browser, {"backup.max_size_gb" => "0"}))
    reply.status.should eq(422)
    reply.body.should contain("Most backup space per VM (GB): must be at least 1")
    reply = browser.post("/system/defaults/backups", backups_form(browser, {"backup.keep_daily" => "0", "backup.frequency" => "hourly"}))
    reply.status.should eq(422)
    reply.body.should contain("Keep daily backups: must be at least 1")
    reply.body.should contain("Back up: pick one of the options")
    Hotdish::Settings.int("backup.keep_daily").should eq(7)
  end

  it "records the backup defaults a new vm was made with" do
    signed_in_browser
    Hotdish::Settings.set("backup.keep_monthly", "3")
    kept = Hash(String, String).from_json(Hotdish::VMs::CreatedWith.snapshot)
    kept["backup.keep_monthly"].should eq("3")
    kept["backup.frequency"].should eq("daily")
    kept["backup.max_size_gb"].should eq("")
    kept.has_key?("backup.warn_total_gb").should be_false
  end
end
