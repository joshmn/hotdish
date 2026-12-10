require "../spec_helper"
require "kemal"
require "../../src/hotdish/web/controllers/integrations_controller"
require "../../src/hotdish/web/controllers/defaults_controller"

def form_actor : Hotdish::Audit::Actor
  Hotdish::Audit::Actor.new("admin", "10.0.0.1")
end

def card(id : String) : Hotdish::Web::Forms::SettingsForm::Card
  Hotdish::Web::Forms::IntegrationForm.find_card(id).as(Hotdish::Web::Forms::SettingsForm::Card)
end

def last_audit_details : JSON::Any
  JSON.parse(Hotdish.db.reader.query_one("SELECT details FROM audit_log ORDER BY id DESC LIMIT 1", as: String))
end

describe Hotdish::Web::Forms::SettingsForm do
  it "saves plain fields and encrypts secret fields" do
    params = {"s3.endpoint" => "https://s3.example.com", "s3.region" => "eu-west-1", "s3.bucket" => "backups", "s3.prefix" => "hd", "s3.access_key" => "AKIAEXAMPLE", "s3.secret_key" => "TOPSECRETVALUE", "s3.path_style" => "true"}
    result = Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields, params, form_actor, "integrations.s3")
    result.ok?.should be_true
    Hotdish::Settings.string("s3.bucket").should eq("backups")
    Hotdish::Settings.bool("s3.path_style").should be_true
    Hotdish::Settings.secret("s3.secret_key").should eq("TOPSECRETVALUE")
    Hotdish::Settings.secret("s3.access_key").should eq("AKIAEXAMPLE")
    Hotdish.db.reader.query_one("SELECT value FROM settings WHERE key = 's3.secret_key'", as: String).should_not contain("TOPSECRET")
  end

  it "audits which fields changed and never the values of secrets" do
    params = {"s3.endpoint" => "https://s3.example.com", "s3.region" => "eu-west-1", "s3.bucket" => "backups", "s3.secret_key" => "TOPSECRETVALUE"}
    Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields, params, form_actor, "integrations.s3")
    raw = Hotdish.db.reader.query_one("SELECT details FROM audit_log ORDER BY id DESC LIMIT 1", as: String)
    raw.should_not contain("TOPSECRETVALUE")
    raw.should_not contain("s3.example.com")
    fields = last_audit_details["fields"].as_a.map(&.as_s)
    fields.should contain("s3.secret_key")
    fields.should contain("s3.bucket")
    fields.should_not contain("s3.access_key")
    row = Hotdish.db.reader.query_one("SELECT action, target, actor FROM audit_log ORDER BY id DESC LIMIT 1") { |rs| {rs.read(String), rs.read(String), rs.read(String)} }
    row.should eq({"settings.update", "integrations.s3", "admin"})
  end

  it "leaves a secret alone when its field is blank or missing" do
    Hotdish::Settings.set_secret("s3.secret_key", "kept")
    params = {"s3.region" => "us-east-1", "s3.bucket" => "b", "s3.secret_key" => ""}
    result = Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields, params, form_actor, "integrations.s3")
    result.changed.should_not contain("s3.secret_key")
    Hotdish::Settings.secret("s3.secret_key").should eq("kept")
  end

  it "writes nothing and audits nothing when validation fails" do
    params = {"s3.endpoint" => "ftp://nope", "s3.region" => "", "s3.bucket" => "backups", "s3.secret_key" => "TOPSECRETVALUE"}
    result = Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields, params, form_actor, "integrations.s3")
    result.ok?.should be_false
    result.errors.size.should eq(2)
    Hotdish::Settings.string("s3.bucket").should eq("")
    Hotdish::Settings.secret_set?("s3.secret_key").should be_false
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64).should eq(0)
  end

  it "audits nothing when nothing changed" do
    params = {"s3.region" => "us-east-1", "s3.bucket" => "", "s3.prefix" => "hotdish", "s3.endpoint" => ""}
    Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields.reject { |field| field.key == "s3.bucket" }, params, form_actor, "integrations.s3").changes.should be_empty
    Hotdish.db.reader.query_one("SELECT COUNT(*) FROM audit_log", as: Int64).should eq(0)
  end

  it "treats a missing checkbox as off" do
    Hotdish::Settings.set("s3.path_style", "true")
    params = {"s3.region" => "us-east-1", "s3.bucket" => "b"}
    result = Hotdish::Web::Forms::SettingsForm.apply(card("s3").fields, params, form_actor, "integrations.s3")
    result.changed.should contain("s3.path_style")
    Hotdish::Settings.bool("s3.path_style").should be_false
  end

  it "validates smtp fields" do
    fields = card("smtp").fields
    good = {"smtp.host" => "mail.example.com", "smtp.port" => "465", "smtp.tls" => "implicit", "smtp.username" => "me", "smtp.from" => "hotdish@example.com", "smtp.recipients" => "a@example.com b@example.com,c@example.com"}
    Hotdish::Web::Forms::SettingsForm.apply(fields, good, form_actor, "integrations.smtp").ok?.should be_true
    Hotdish::Settings.int("smtp.port").should eq(465)
    Hotdish::Settings.get("smtp.recipients").should eq("a@example.com, b@example.com, c@example.com")
    bad = good.merge({"smtp.port" => "70000", "smtp.tls" => "ssl", "smtp.from" => "nope", "smtp.recipients" => "a@example.com, nope"})
    result = Hotdish::Web::Forms::SettingsForm.apply(fields, bad, form_actor, "integrations.smtp")
    result.errors.size.should eq(4)
    Hotdish::Settings.int("smtp.port").should eq(465)
  end

  it "validates tailscale tags and tailnet" do
    fields = card("tailscale").fields
    params = {"tailscale.oauth_client_id" => "kid", "tailscale.oauth_client_secret" => "sek", "tailscale.tailnet" => "example.com", "tailscale.tags" => "tag:hotdish tag:vm"}
    Hotdish::Web::Forms::SettingsForm.apply(fields, params, form_actor, "integrations.tailscale").ok?.should be_true
    Hotdish::Settings.get("tailscale.tags").should eq("tag:hotdish, tag:vm")
    Hotdish::Settings.secret("tailscale.oauth_client_secret").should eq("sek")
    Hotdish::Web::Forms::SettingsForm.apply(fields, params.merge({"tailscale.tags" => "hotdish"}), form_actor, "integrations.tailscale").ok?.should be_false
    Hotdish::Web::Forms::SettingsForm.apply(fields, params.merge({"tailscale.tailnet" => "bad tailnet"}), form_actor, "integrations.tailscale").ok?.should be_false
  end

  it "validates the dead man's switch" do
    fields = card("deadman").fields
    Hotdish::Web::Forms::SettingsForm.apply(fields, {"deadman.url" => "https://hc-ping.com/abc", "deadman.interval_seconds" => "120"}, form_actor, "integrations.deadman").ok?.should be_true
    Hotdish::Settings.int("deadman.interval_seconds").should eq(120)
    Hotdish::Web::Forms::SettingsForm.apply(fields, {"deadman.url" => "hc-ping.com/abc", "deadman.interval_seconds" => "5"}, form_actor, "integrations.deadman").errors.size.should eq(2)
  end

  it "reports the secret state without exposing values" do
    Hotdish::Settings.set_secret("smtp.password", "hunter2")
    Hotdish::Settings.secret_set?("smtp.password").should be_true
    values = Hotdish::Web::Forms::SettingsForm.current_values(card("smtp").fields)
    values.keys.should_not contain("smtp.password")
    values.values.none?(&.includes?("hunter2")).should be_true
  end

  it "records old and new values for non-secret defaults" do
    fields = Hotdish::Web::Forms::DefaultsForm.fields
    params = Hotdish::Web::Forms::SettingsForm.current_values(fields).merge({"vm.vcpus" => "4", "capacity.vcpu_ratio" => "6"})
    result = Hotdish::Web::Forms::SettingsForm.apply(fields, params, form_actor, "defaults", record_values: true)
    result.ok?.should be_true
    result.changed.sort.should eq(["capacity.vcpu_ratio", "vm.vcpus"])
    changes = last_audit_details["changes"]
    changes["vm.vcpus"]["from"].as_s.should eq("2")
    changes["vm.vcpus"]["to"].as_s.should eq("4")
    Hotdish::Settings.float("capacity.vcpu_ratio").should eq(6.0)
  end

  it "enforces the defaults limits" do
    fields = Hotdish::Web::Forms::DefaultsForm.fields
    base = Hotdish::Web::Forms::SettingsForm.current_values(fields)
    {
      "vm.vcpus"                 => "0",
      "vm.username"              => "Bad Name",
      "vm.dns"                   => "1.1.1.1, nope",
      "audit.retention_days"     => "7",
      "capacity.ram_overcommit"  => "0.1",
      "capacity.vcpu_ratio"      => "abc",
      "terminal.idle_minutes"    => "99999",
      "capacity.disk_overcommit" => "NaN",
    }.each do |key, value|
      result = Hotdish::Web::Forms::SettingsForm.apply(fields, base.merge({key => value}), form_actor, "defaults")
      result.ok?.should be_false
    end
  end

  it "stores normalized numbers" do
    fields = Hotdish::Web::Forms::DefaultsForm.fields
    params = Hotdish::Web::Forms::SettingsForm.current_values(fields).merge({"vm.ram_mb" => " 4096 ", "capacity.disk_overcommit" => "2", "vm.dns" => "8.8.8.8 1.1.1.1"})
    Hotdish::Web::Forms::SettingsForm.apply(fields, params, form_actor, "defaults").ok?.should be_true
    Hotdish::Settings.get("vm.ram_mb").should eq("4096")
    Hotdish::Settings.get("capacity.disk_overcommit").should eq("2.0")
    Hotdish::Settings.get("vm.dns").should eq("8.8.8.8,1.1.1.1")
  end
end
