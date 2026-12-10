require "../auth/route_support"
require "../../src/hotdish/s3/providers"

private def provider(id : String) : Hotdish::S3::Providers::Provider
  Hotdish::S3::Providers.find(id).as(Hotdish::S3::Providers::Provider)
end

private def detect(endpoint : String, region : String = "") : {String, String}
  found = Hotdish::S3::Providers.detect(endpoint, region)
  {found.id, found.value}
end

private def provider_form(browser : RouteBrowser, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
  {"_csrf" => browser.csrf, "s3.region" => "us-east-1", "s3.bucket" => "backups", "s3.prefix" => "hotdish", "s3.endpoint" => ""}.merge(extra)
end

describe Hotdish::S3::Providers do
  it "has a unique id and plain ascii copy for every provider" do
    ids = Hotdish::S3::Providers::ALL.map(&.id)
    ids.uniq.size.should eq(ids.size)
    ids.first.should eq("aws")
    ids.last.should eq("other")
    Hotdish::S3::Providers.catalog_json.each_char { |char| (char.ord < 128).should be_true }
    Hotdish::S3::Providers::ALL.each do |item|
      [item.label, item.keys, item.note, item.value_help].compact.each do |text|
        text.should_not contain("--")
        text.should_not contain("!")
      end
      item.regions.map(&.code).uniq!.size.should eq(item.regions.size)
      item.host_regex if item.host
    end
  end

  it "builds each provider's endpoint from the value the person has" do
    Hotdish::S3::Providers.endpoint_for(provider("aws"), "eu-west-1").should eq("")
    Hotdish::S3::Providers.endpoint_for(provider("r2"), "0123456789abcdef0123456789abcdef").should eq("https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com")
    Hotdish::S3::Providers.endpoint_for(provider("r2"), "https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com/backups").should eq("https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com")
    Hotdish::S3::Providers.endpoint_for(provider("b2"), " s3.us-west-004.backblazeb2.com ").should eq("https://s3.us-west-004.backblazeb2.com")
    Hotdish::S3::Providers.endpoint_for(provider("wasabi"), "eu-central-2").should eq("https://s3.eu-central-2.wasabisys.com")
    Hotdish::S3::Providers.endpoint_for(provider("spaces"), "nyc3").should eq("https://nyc3.digitaloceanspaces.com")
    Hotdish::S3::Providers.endpoint_for(provider("hetzner"), "fsn1").should eq("https://fsn1.your-objectstorage.com")
    Hotdish::S3::Providers.endpoint_for(provider("scaleway"), "fr-par").should eq("https://s3.fr-par.scw.cloud")
    Hotdish::S3::Providers.endpoint_for(provider("ovh"), "eu-west-par").should eq("https://s3.eu-west-par.io.cloud.ovh.net")
    Hotdish::S3::Providers.endpoint_for(provider("linode"), "us-sea-9.linodeobjects.com").should eq("https://us-sea-9.linodeobjects.com")
    Hotdish::S3::Providers.endpoint_for(provider("vultr"), "ewr1.vultrobjects.com").should eq("https://ewr1.vultrobjects.com")
    Hotdish::S3::Providers.endpoint_for(provider("minio"), "http://10.0.0.5:9000/").should eq("http://10.0.0.5:9000")
    Hotdish::S3::Providers.endpoint_for(provider("wasabi"), "").should eq("")
  end

  it "picks the region and path style each provider documents" do
    Hotdish::S3::Providers.region_for(provider("aws"), "eu-west-1", "us-east-1").should eq("eu-west-1")
    Hotdish::S3::Providers.region_for(provider("r2"), "0123456789abcdef0123456789abcdef", "us-east-1").should eq("auto")
    Hotdish::S3::Providers.region_for(provider("b2"), "s3.eu-central-003.backblazeb2.com", "us-east-1").should eq("eu-central-003")
    Hotdish::S3::Providers.region_for(provider("spaces"), "fra1", "eu-west-1").should eq("us-east-1")
    Hotdish::S3::Providers.region_for(provider("hetzner"), "nbg1", "").should eq("nbg1")
    Hotdish::S3::Providers.region_for(provider("linode"), "us-sea-9.linodeobjects.com", "").should eq("us")
    Hotdish::S3::Providers.region_for(provider("minio"), "https://minio.example.com", "").should eq("us-east-1")
    Hotdish::S3::Providers.region_for(provider("minio"), "https://minio.example.com", "home").should eq("home")
    Hotdish::S3::Providers::ALL.select(&.path_style).map(&.id).should eq(["minio"])
  end

  it "recognizes a saved endpoint so the form reopens on the right provider" do
    detect("", "eu-west-1").should eq({"aws", "eu-west-1"})
    detect("", "nowhere-1").should eq({"aws", ""})
    detect("https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com").should eq({"r2", "0123456789abcdef0123456789abcdef"})
    detect("https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com").should eq({"r2", "https://0123456789abcdef0123456789abcdef.eu.r2.cloudflarestorage.com"})
    detect("https://s3.us-west-004.backblazeb2.com").should eq({"b2", "s3.us-west-004.backblazeb2.com"})
    detect("https://s3.wasabisys.com").should eq({"wasabi", "us-east-1"})
    detect("https://s3.eu-central-2.wasabisys.com").should eq({"wasabi", "eu-central-2"})
    detect("https://s3.nl-1.wasabisys.com", "eu-central-1").should eq({"wasabi", "eu-central-1"})
    detect("nyc3.digitaloceanspaces.com").should eq({"spaces", "nyc3"})
    detect("https://hel1.your-objectstorage.com").should eq({"hetzner", "hel1"})
    detect("https://s3.it-mil.scw.cloud").should eq({"scaleway", "it-mil"})
    detect("https://s3.gra.io.cloud.ovh.net").should eq({"ovh", "gra"})
    detect("https://s3.gra.perf.cloud.ovh.net", "gra").should eq({"ovh", "gra"})
    detect("https://us-ord-10.linodeobjects.com").should eq({"linode", "us-ord-10.linodeobjects.com"})
    detect("https://sjc1.vultrobjects.com").should eq({"vultr", "sjc1.vultrobjects.com"})
    detect("http://10.0.0.5:9000").should eq({"other", ""})
    detect("https://s3.us-east-1.amazonaws.com").should eq({"other", ""})
  end

  it "only fills the helper when the saved settings match the provider" do
    Hotdish::S3::Providers.value_for(provider("minio"), "http://10.0.0.5:9000", "us-east-1").should eq("http://10.0.0.5:9000")
    Hotdish::S3::Providers.value_for(provider("hetzner"), "https://fsn1.your-objectstorage.com", "fsn1").should eq("fsn1")
    Hotdish::S3::Providers.value_for(provider("hetzner"), "https://storage.example.com", "fsn1").should be_nil
    Hotdish::S3::Providers.value_for(provider("aws"), "https://storage.example.com", "us-east-1").should be_nil
    Hotdish::S3::Providers.value_for(provider("other"), "https://storage.example.com", "us-east-1").should eq("")
  end
end

describe "s3 provider setting" do
  it "infers the provider for installs that never saved one" do
    Hotdish::Web::Forms::SettingsForm.effective("s3.provider").should eq("aws")
    Hotdish::Settings.set("s3.endpoint", "https://storage.example.com")
    Hotdish::Web::Forms::SettingsForm.effective("s3.provider").should eq("other")
    Hotdish::Settings.set("s3.endpoint", "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com")
    Hotdish::Web::Forms::SettingsForm.effective("s3.provider").should eq("r2")
    Hotdish::Settings.set("s3.provider", "minio")
    Hotdish::Web::Forms::SettingsForm.effective("s3.provider").should eq("minio")
  end

  it "saves the chosen provider with the settings the backend reads" do
    browser = signed_in_browser
    form = provider_form(browser, {"s3.provider" => "hetzner", "s3.endpoint" => "https://fsn1.your-objectstorage.com", "s3.region" => "fsn1"})
    browser.post("/system/integrations/s3", form).status.should eq(302)
    Hotdish::Settings.string("s3.provider").should eq("hetzner")
    Hotdish::Settings.string("s3.endpoint").should eq("https://fsn1.your-objectstorage.com")
    Hotdish::Settings.string("s3.region").should eq("fsn1")
    Hotdish::Settings.bool("s3.path_style").should be_false
  end

  it "leaves the provider alone when a form or script doesn't send one" do
    browser = signed_in_browser
    Hotdish::Settings.set("s3.provider", "wasabi")
    browser.post("/system/integrations/s3", provider_form(browser, {"s3.bucket" => "other-bucket"})).status.should eq(302)
    Hotdish::Settings.string("s3.provider").should eq("wasabi")
    details = JSON.parse(Hotdish.db.reader.query_one("SELECT details FROM audit_log ORDER BY id DESC LIMIT 1", as: String))
    details["fields"].as_a.map(&.as_s).should_not contain("s3.provider")
  end

  it "refuses a provider it doesn't know" do
    browser = signed_in_browser
    reply = browser.post("/system/integrations/s3", provider_form(browser, {"s3.provider" => "nope"}))
    reply.status.should eq(422)
    Hotdish::Settings.stored?("s3.provider").should be_false
  end

  it "reopens on the saved provider with its value filled in" do
    browser = signed_in_browser
    Hotdish::Settings.set("s3.provider", "r2")
    Hotdish::Settings.set("s3.endpoint", "https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com")
    Hotdish::Settings.set("s3.region", "auto")
    body = browser.get("/system/integrations/s3").body
    body.should contain(%(<option value="r2" selected>Cloudflare R2</option>))
    body.should contain(%(value="0123456789abcdef0123456789abcdef"))
    body.should contain("Account ID")
    body.should contain(%(class="accordion-collapse collapse" id="s3_advanced"))
    body.should contain("data-s3-catalog=")
    body.should contain(%(src="/assets/js/s3.js?v=))
    body.should contain(%(name="s3.endpoint"))
    body.should contain(%(name="s3.path_style"))
  end

  it "opens the advanced settings for other storage and for edited presets" do
    browser = signed_in_browser
    Hotdish::Settings.set("s3.endpoint", "https://storage.example.com")
    body = browser.get("/system/integrations/s3").body
    body.should contain(%(<option value="other" selected>))
    body.should contain(%(class="accordion-collapse collapse show" id="s3_advanced"))
    Hotdish::Settings.set("s3.provider", "hetzner")
    body = browser.get("/system/integrations/s3").body
    body.should contain(%(<option value="hetzner" selected>))
    body.should contain(%(class="accordion-collapse collapse show" id="s3_advanced"))
    body.should_not match(/id="s3_provider_value" required/)
  end

  it "shows a region list for region-based providers" do
    browser = signed_in_browser
    Hotdish::Settings.set("s3.region", "eu-central-1")
    body = browser.get("/system/integrations/s3").body
    body.should contain(%(<option value="aws" selected>Amazon S3</option>))
    body.should contain(%(<option value="eu-central-1" selected>Europe (Frankfurt)</option>))
    body.should contain(%(class="accordion-collapse collapse" id="s3_advanced"))
  end

  it "keeps other integration pages on their plain fields" do
    browser = signed_in_browser
    body = browser.get("/system/integrations/smtp").body
    body.should_not contain("data-s3-providers")
    body.should_not contain("js/s3.js")
  end
end
