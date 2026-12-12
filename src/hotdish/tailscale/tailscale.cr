require "./client"
require "./panel_node"

module Hotdish
  module Tailscale
    Log = ::Log.for("tailscale")

    @@client : Client? = nil
    @@signature : String? = nil
    @@mutex = Mutex.new

    class_property client_override : Client? = nil

    def self.oauth_configured? : Bool
      !Settings.string("tailscale.oauth_client_id").empty? && !(Settings.secret("tailscale.oauth_client_secret") || "").empty?
    end

    def self.client? : Client?
      if override = client_override
        return override
      end
      client_id = Settings.string("tailscale.oauth_client_id")
      client_secret = Settings.secret("tailscale.oauth_client_secret") || ""
      return if client_id.empty? || client_secret.empty?
      tailnet = Settings.string("tailscale.tailnet")
      tailnet = "-" if tailnet.empty?
      signature = "#{client_id}\n#{client_secret}\n#{tailnet}"
      @@mutex.synchronize do
        unless @@signature == signature && @@client
          @@client = Client.new(client_id, client_secret, tailnet)
          @@signature = signature
        end
        @@client
      end
    end

    def self.auth_key_for(vm_name : String) : String?
      if client = client?
        tags = Settings.list("tailscale.tags")
        return client.mint_auth_key(tags, "hotdish #{vm_name}")
      end
      static = Settings.secret("tailscale.auth_key")
      return static if static && !static.empty?
      Log.info { "tailscale isn't configured, skipping the auth key for #{vm_name}" }
      nil
    end

    def self.check : {Bool, String}
      if client = client?
        devices = client.devices
        online = devices.count(&.online)
        {true, "OAuth client works, #{devices.size} #{devices.size == 1 ? "device" : "devices"} on the tailnet (#{online} online)."}
      elsif (static = Settings.secret("tailscale.auth_key")) && !static.empty?
        {true, "A static auth key is set. Add an OAuth client so Hot Dish can list devices and remove them when VMs are deleted."}
      else
        {false, "Tailscale isn't configured."}
      end
    rescue error : Error
      {false, (error.message || "the Tailscale check failed").sub(/\A./, &.upcase)}
    end

    def self.test : String
      check[1]
    end
  end
end
