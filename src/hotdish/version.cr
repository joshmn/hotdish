module Hotdish
  VERSION = {{ `shards version "#{__DIR__}/../.."`.chomp.stringify }}
  BUILD   = {{ `sh "#{__DIR__}/../../script/build-id"`.chomp.stringify }}

  def self.version_text(version : String = VERSION, build : String = BUILD) : String
    build.empty? ? version : "#{version} (#{build})"
  end
end
