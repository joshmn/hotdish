require "./support/all"

private def fields(pairs : Hash(String, String | Array(String))) : Hotdish::Web::Params::Fields
  result = Hotdish::Web::Params::Fields.new
  pairs.each { |key, value| result[key] = value }
  result
end

private def form(query : String) : Hotdish::Web::Params::Fields
  Hotdish::Web::Params.from_form(HTTP::Params.parse(query))
end

describe Hotdish::Web::Params do
  describe "sizes" do
    it "reads RAM in megabytes and gigabytes" do
      Hotdish::Web::Params.ram_mb("4G").should eq(4096)
      Hotdish::Web::Params.ram_mb("512M").should eq(512)
      Hotdish::Web::Params.ram_mb("2gb").should eq(2048)
      Hotdish::Web::Params.ram_mb("1.5G").should eq(1536)
      Hotdish::Web::Params.ram_mb(" 4 G ").should eq(4096)
      Hotdish::Web::Params.ram_mb("2048").should eq(2048)
      Hotdish::Web::Params.ram_mb("").should be_nil
      Hotdish::Web::Params.ram_mb(nil).should be_nil
    end

    it "reads disk in gigabytes and rounds partial gigabytes up" do
      Hotdish::Web::Params.disk_gb("40G").should eq(40)
      Hotdish::Web::Params.disk_gb("40").should eq(40)
      Hotdish::Web::Params.disk_gb("1T").should eq(1024)
      Hotdish::Web::Params.disk_gb("512M").should eq(1)
      Hotdish::Web::Params.disk_gb("1536M").should eq(2)
    end

    it "rejects sizes it can't read" do
      ["abc", "4X", "-1G", "G", "0", "0G", "1e9G"].each do |bad|
        expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.ram_mb(bad) }
      end
      expect_raises(Hotdish::VMs::ValidationError, /Disk/) { Hotdish::Web::Params.disk_gb("lots") }
    end

    it "labels sizes the way it parses them" do
      Hotdish::Web::Params.mb_label(4096_i64).should eq("4G")
      Hotdish::Web::Params.mb_label(1536_i64).should eq("1536M")
      Hotdish::Web::Params.mb_label(512_i64).should eq("512M")
      Hotdish::Web::Params.gb_label(40_i64).should eq("40G")
      Hotdish::Web::Params.size_text(4096_i64).should eq("4 GB")
      Hotdish::Web::Params.size_text(1536_i64).should eq("1.5 GB")
      Hotdish::Web::Params.size_text(512_i64).should eq("512 MB")
    end
  end

  describe "numbers and booleans" do
    it "parses whole numbers" do
      Hotdish::Web::Params.int("42", "Thing").should eq(42)
      Hotdish::Web::Params.int(" 7 ", "Thing").should eq(7)
      Hotdish::Web::Params.int("", "Thing").should be_nil
      expect_raises(Hotdish::VMs::ValidationError, /Thing/) { Hotdish::Web::Params.int("4.5", "Thing") }
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.int32("99999999999", "Thing") }
    end

    it "parses booleans with a default" do
      ["1", "true", "on", "yes", "TRUE"].each { |value| Hotdish::Web::Params.bool(value, false).should be_true }
      ["0", "false", "off", "no", "False"].each { |value| Hotdish::Web::Params.bool(value, true).should be_false }
      Hotdish::Web::Params.bool(nil, true).should be_true
      Hotdish::Web::Params.bool("", false).should be_false
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.bool("maybe", true) }
    end
  end

  describe "field sources" do
    it "reads forms, collecting bracketed keys into lists and keeping the last repeated value" do
      parsed = form("name=web01&baseline=false&baseline=true&ssh_key_ids%5B%5D=1&ssh_key_ids%5B%5D=2")
      parsed["name"].should eq("web01")
      parsed["baseline"].should eq("true")
      parsed["ssh_key_ids"].should eq(["1", "2"])
    end

    it "reads JSON values of any scalar type" do
      json = JSON.parse(%({"name": "web01", "vcpus": 4, "ram": 4096, "protected": false, "ssh_key_ids": [1, "2"], "address": null, "nested": {"a": 1}})).as_h
      parsed = Hotdish::Web::Params.from_json(json)
      parsed["vcpus"].should eq("4")
      parsed["protected"].should eq("false")
      parsed["ssh_key_ids"].should eq(["1", "2"])
      parsed.has_key?("address").should be_false
      parsed.has_key?("nested").should be_false
    end
  end

  describe "create" do
    it "fills defaults from settings" do
      params = Hotdish::Web::Params.create(form("name=web01"))
      params.name.should eq("web01")
      params.vcpus.should eq(Hotdish::Settings.int("vm.vcpus"))
      params.ram_mb.should eq(Hotdish::Settings.int("vm.ram_mb").to_i64)
      params.disk_gb.should eq(Hotdish::Settings.int("vm.disk_gb").to_i64)
      params.address.should be_nil
      params.ssh_key_ids.should be_nil
      params.baseline.should eq(Hotdish::Settings.bool("vm.baseline_default"))
      params.protected.should be_true
      params.script_ids.should eq([] of Int64)
      params.host_id.should be_nil
    end

    it "reads a form the way the new VM page posts it" do
      query = "name=web01&host_id=1&image_id=1&vcpus=4&ram=8G&disk=80G&address_mode=pick&address=10.0.0.20" \
              "&ssh_keys_sent=1&ssh_key_ids%5B%5D=3&baseline=false&baseline=true&protected=false&script_id="
      params = Hotdish::Web::Params.create(form(query))
      params.host_id.should eq(1)
      params.image_id.should eq(1)
      params.vcpus.should eq(4)
      params.ram_mb.should eq(8192)
      params.disk_gb.should eq(80)
      params.address.should eq("10.0.0.20")
      params.ssh_key_ids.should eq([3_i64])
      params.baseline.should be_true
      params.protected.should be_false
      params.script_ids.should eq([] of Int64)
    end

    it "refuses pick mode without an address" do
      expect_raises(Hotdish::VMs::ValidationError, /pick an address/) { Hotdish::Web::Params.create(form("name=web01&address_mode=pick")) }
      expect_raises(Hotdish::VMs::ValidationError, /pick an address/) { Hotdish::Web::Params.create(form("name=web01&address_mode=pick&address=")) }
    end

    it "treats auto as no address and no checked keys as no keys" do
      params = Hotdish::Web::Params.create(form("name=web01&address_mode=auto&address=10.0.0.20&ssh_keys_sent=1"))
      params.address.should be_nil
      params.ssh_key_ids.should eq([] of Int64)
      Hotdish::Web::Params.create(form("name=web01&address=auto")).address.should be_nil
    end

    it "reads a JSON body the way the CLI sends it" do
      json = JSON.parse(%({"name": "api01", "cpu": 2, "ram": "4G", "disk": 40, "ip": "10.0.0.9", "protected": false, "ssh_key_ids": [1, 2]})).as_h
      params = Hotdish::Web::Params.create(Hotdish::Web::Params.from_json(json))
      params.vcpus.should eq(2)
      params.ram_mb.should eq(4096)
      params.disk_gb.should eq(40)
      params.address.should eq("10.0.0.9")
      params.protected.should be_false
      params.ssh_key_ids.should eq([1_i64, 2_i64])
    end

    it "accepts numbers for RAM as megabytes and strings with units" do
      numeric = Hotdish::Web::Params.from_json(JSON.parse(%({"name": "a", "ram": 4096})).as_h)
      Hotdish::Web::Params.create(numeric).ram_mb.should eq(4096)
      strings = Hotdish::Web::Params.from_json(JSON.parse(%({"name": "a", "ram": "512M", "ram_mb": null})).as_h)
      Hotdish::Web::Params.create(strings).ram_mb.should eq(512)
    end

    it "looks up hosts, images and scripts by name" do
      script = Hotdish::VMs::Scripts.create("rails", "echo hi", Hotdish::Audit::Actor.system)
      body = fields({"name" => "a", "host" => "local", "image" => "ubuntu-24.04", "script" => "rails"})
      params = Hotdish::Web::Params.create(body)
      params.host_id.should eq(1)
      params.image_id.should eq(Hotdish::VMs::Images.find_by_name?("ubuntu-24.04").not_nil!.id)
      params.script_ids.should eq([script.id])
    end

    it "reads several scripts from a form, a JSON list or the old single field" do
      rails = Hotdish::VMs::Scripts.create("rails", "echo hi", Hotdish::Audit::Actor.system)
      redis = Hotdish::VMs::Scripts.create("redis", "echo hi", Hotdish::Audit::Actor.system)
      Hotdish::Web::Params.create(form("name=a&script_ids%5B%5D=#{redis.id}&script_ids%5B%5D=#{rails.id}")).script_ids.should eq([redis.id, rails.id])
      json = Hotdish::Web::Params.from_json(JSON.parse(%({"name": "a", "script_ids": [#{rails.id}, "redis"]})).as_h)
      Hotdish::Web::Params.create(json).script_ids.should eq([rails.id, redis.id])
      Hotdish::Web::Params.create(form("name=a&script_id=#{rails.id}")).script_ids.should eq([rails.id])
      Hotdish::Web::Params.create(fields({"name" => "a", "script" => "none"})).script_ids.should eq([] of Int64)
      expect_raises(Hotdish::VMs::ValidationError, /no startup script named nope/) { Hotdish::Web::Params.script_ids(fields({"script_ids" => ["nope"]})) }
    end

    it "raises validation errors for unknown names and bad values" do
      expect_raises(Hotdish::VMs::ValidationError, /no host named/) { Hotdish::Web::Params.create(fields({"name" => "a", "host" => "nope"})) }
      expect_raises(Hotdish::VMs::ValidationError, /no image named/) { Hotdish::Web::Params.create(fields({"name" => "a", "image" => "nope"})) }
      expect_raises(Hotdish::VMs::ValidationError, /no startup script/) { Hotdish::Web::Params.create(fields({"name" => "a", "script" => "nope"})) }
      expect_raises(Hotdish::VMs::ValidationError, /vCPUs/) { Hotdish::Web::Params.create(fields({"name" => "a", "vcpus" => "two"})) }
      expect_raises(Hotdish::VMs::ValidationError, /RAM/) { Hotdish::Web::Params.create(fields({"name" => "a", "ram" => "plenty"})) }
      expect_raises(Hotdish::VMs::ValidationError, /SSH key/) { Hotdish::Web::Params.create(fields({"name" => "a", "ssh_key_ids" => ["x"]})) }
    end
  end

  describe "resize" do
    it "leaves blank fields unchanged" do
      change = Hotdish::Web::Params.resize(form("vcpus=&ram=8G&disk=&restart=true"))
      change.vcpus.should be_nil
      change.ram_mb.should eq(8192)
      change.disk_gb.should be_nil
      change.restart.should be_true
    end

    it "defaults to no restart" do
      Hotdish::Web::Params.resize(form("vcpus=4")).restart.should be_false
    end
  end

  describe "commands" do
    it "caps the size and refuses blanks" do
      Hotdish::Web::Params.command(form("command=uptime")).should eq("uptime")
      expect_raises(Hotdish::VMs::ValidationError, /16 KB/) { Hotdish::Web::Params.command(fields({"command" => "a" * 16_385})) }
      Hotdish::Web::Params.command(fields({"command" => "a" * 16_384})).bytesize.should eq(16_384)
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.command(form("command=%20")) }
      expect_raises(Hotdish::VMs::ValidationError) { Hotdish::Web::Params.command(form("")) }
    end
  end

  describe "hosts" do
    it "requires an existing host" do
      Hotdish::Web::Params.existing_host_id(form("host_id=1")).should eq(1)
      expect_raises(Hotdish::VMs::ValidationError, /pick a host/) { Hotdish::Web::Params.existing_host_id(form("host_id=99")) }
      expect_raises(Hotdish::VMs::ValidationError, /pick a host/) { Hotdish::Web::Params.existing_host_id(form("")) }
    end
  end

  describe "word lists" do
    it "splits commas, spaces and newlines in strings and arrays" do
      Hotdish::Web::Params.words(form("dns=1.1.1.1%2C+9.9.9.9%0A8.8.8.8"), "dns").should eq(["1.1.1.1", "9.9.9.9", "8.8.8.8"])
      Hotdish::Web::Params.words(fields({"dns" => ["1.1.1.1", "9.9.9.9,8.8.8.8"]}), "dns").size.should eq(3)
      Hotdish::Web::Params.words(form(""), "dns").should be_empty
    end
  end

  describe "confirm name" do
    it "reads the typed name from the form or the API" do
      Hotdish::Web::Params.confirm_name(form("confirm_name=web01")).should eq("web01")
      Hotdish::Web::Params.confirm_name(form("typed_name=web02")).should eq("web02")
      Hotdish::Web::Params.confirm_name(form("name=web03")).should eq("")
      Hotdish::Web::Params.confirm_name(form("")).should eq("")
    end
  end

  describe "create form" do
    it "rebuilds from posted fields and keeps what the user typed" do
      posted = form("name=Bad_Name&vcpus=3&ram=6G&disk=30G&address=10.0.0.4&ssh_keys_sent=1&baseline=false&protected=false")
      rebuilt = Hotdish::Web::Forms::CreateForm.from_fields(posted)
      rebuilt.name.should eq("Bad_Name")
      rebuilt.vcpus.should eq("3")
      rebuilt.ram.should eq("6G")
      rebuilt.address.should eq("10.0.0.4")
      rebuilt.ssh_key_ids.should eq([] of Int64)
      rebuilt.baseline.should be_false
      rebuilt.protected.should be_false
    end

    it "starts from the settings defaults" do
      defaults = Hotdish::Web::Forms::CreateForm.defaults
      defaults.vcpus.should eq(Hotdish::Settings.int("vm.vcpus").to_s)
      defaults.image_id.should_not be_nil
      defaults.protected.should be_true
      defaults.ssh_key_ids.should be_nil
    end
  end
end
