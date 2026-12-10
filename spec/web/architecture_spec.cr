require "../spec_helper"

describe "application dependency boundaries" do
  it "keeps the framework inside the web adapter" do
    Dir.glob("src/hotdish/**/*.cr").each do |path|
      next if path.starts_with?("src/hotdish/web/")
      source = File.read(path)
      source.should_not match(/require\s+"(?:amber|kemal)(?:\/|\")/), path
      source.should_not contain("Amber::"), path
      source.should_not contain("Kemal::"), path
    end
  end

  it "keeps domain features independent of the web interface" do
    Dir.glob("src/hotdish/**/*.cr").each do |path|
      next if path.starts_with?("src/hotdish/web/") || path == "src/hotdish/server.cr"
      source = File.read(path)
      source.should_not contain("Web::"), path
      source.should_not match(/require\s+"[^\"]*web\//), path
    end
  end
end
