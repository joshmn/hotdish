require "socket"

module Hotdish
  def self.valid_ip?(address : String) : Bool
    Socket::IPAddress.new(address, 0)
    true
  rescue Socket::Error
    false
  end
end
