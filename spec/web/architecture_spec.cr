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

  it "keeps templates independent of data loading and request processing" do
    Dir.glob("src/views/**/*.ecr").each do |path|
      source = File.read(path)
      source.should_not match(/Hotdish::(?!Web::)/), path
      source.should_not match(/\bHotdish\.db\b|\b(?:Settings|RequestData|Repo|Shell|Process)\./), path
      source.should_not match(/context\.(?:request|response)\b/), path
      source.should_not match(/context\.page\.(?:scripts|styles)\s*=/), path
      source.should_not match(/\.sentence\(|\bflashes\(context\)/), path
    end
  end

  it "puts presentation types and forms in their matching namespaces" do
    {"presenters" => "Presenters", "forms" => "Forms"}.each do |directory, namespace|
      Dir.glob("src/hotdish/web/#{directory}/**/*.cr").each do |path|
        source = File.read(path)
        source.should contain("module Hotdish\n  module Web\n    module #{namespace}\n"), path
        source.lines.compact_map { |line| line.match(/^    (?:module|class|struct|record|enum|alias) (\w+)/).try(&.[1]) }.should eq([namespace]), path
      end
    end
  end
end
