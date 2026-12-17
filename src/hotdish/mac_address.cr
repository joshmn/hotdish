module Hotdish
  module MacAddress
    def self.random : String
      bytes = Random::Secure.random_bytes(3)
      "52:54:00:" + bytes.map { |byte| byte.to_s(16).rjust(2, '0') }.join(':')
    end

    def self.taken?(db : DB::Connection | DB::Database, mac : String) : Bool
      !db.query_one?("SELECT 1 FROM vms WHERE lower(mac) = ? UNION ALL SELECT 1 FROM private_network_members WHERE lower(mac) = ? LIMIT 1", mac, mac, as: Int32).nil?
    end
  end
end
