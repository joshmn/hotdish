module Hotdish
  module VMs
    module IpPool
      record VlanMatch, strict : Bool, vlan : Int32? do
        def self.any : VlanMatch
          new(false, nil)
        end

        def self.only(vlan : Int32?) : VlanMatch
          new(true, vlan)
        end

        def strict? : Bool
          strict
        end

        def allows?(other : Int32?) : Bool
          !strict || other == vlan
        end
      end
    end
  end
end
