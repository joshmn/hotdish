require "../auth/route_support"

private def vm_defaults_form(browser : RouteBrowser, extra : Hash(String, String)) : Hash(String, String)
  card = Hotdish::Web::Forms::DefaultsForm.find_card("vm").not_nil!
  form = {"_csrf" => browser.csrf}
  form.merge!(Hotdish::Web::Forms::SettingsForm.current_values(card.fields))
  form.merge(extra)
end

describe "the default ISO folder on the Defaults page" do
  it "won't move it while an ISO is still arriving on a host that follows it" do
    browser = signed_in_browser
    Hotdish.db.writer.exec("INSERT INTO hosts (id, name, kind, status) VALUES (7, 'pv7', 'remote', 'online')")
    Hotdish.db.writer.exec("INSERT INTO isos (host_id, name, source, status, created_by) VALUES (7, 'debian.iso', 'upload', 'uploading', 'josh')")
    reply = browser.post("/system/defaults/vm", vm_defaults_form(browser, {"iso.folder" => "/srv/media/isos"}))
    reply.status.should eq(422)
    reply.body.should contain("debian.iso is still on the way into /var/lib/hotdish/isos on pv7")
    Hotdish::Isos.default_folder.should eq("/var/lib/hotdish/isos")
    Hotdish.db.writer.exec("UPDATE isos SET status = 'ready'")
    browser.post("/system/defaults/vm", vm_defaults_form(browser, {"iso.folder" => "/srv/media/isos"})).status.should eq(302)
    Hotdish::Isos.default_folder.should eq("/srv/media/isos")
  end
end
