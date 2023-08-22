require "../files"
require "yaml"
require "./errors"

module Hotdish
  module CLI
    class Credentials
      include YAML::Serializable

      property url : String
      property token : String

      def initialize(@url : String, @token : String)
      end

      def self.path : String
        ENV["HOTDISH_CREDENTIALS"]? || File.join(config_home, "hotdish", "credentials")
      end

      def self.config_home : String
        xdg = ENV["XDG_CONFIG_HOME"]?
        return xdg if xdg && !xdg.empty?
        File.join(ENV["HOME"]? || Dir.current, ".config")
      end

      def self.resolve(path : String = self.path) : Credentials
        url = ENV["HOTDISH_URL"]?
        token = ENV["HOTDISH_TOKEN"]?
        return new(url, token) if url && token && !url.empty? && !token.empty?
        load(path)
      end

      def self.load(path : String = self.path) : Credentials
        raise Failure.new("not logged in yet, run: hotdish login <panel-url>") unless File.exists?(path)
        loaded = from_yaml(File.read(path))
        raise Failure.new("#{path} has no url or token in it, run hotdish login again") if loaded.url.empty? || loaded.token.empty?
        loaded
      rescue YAML::ParseException
        raise Failure.new("couldn't parse #{path}, run hotdish login again")
      end

      def self.insecure?(path : String = self.path) : Bool
        return false unless File.exists?(path)
        (File.info(path).permissions.value & 0o077) != 0
      end

      def save(path : String = Credentials.path) : Nil
        Dir.mkdir_p(File.dirname(path), 0o700)
        Hotdish.delete_file?(path)
        File.write(path, to_yaml, perm: 0o600)
        File.chmod(path, 0o600)
      end
    end
  end
end
