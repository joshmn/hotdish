module Hotdish
  module Backups
    module DrillSize
      def self.for(vm : VMs::VM) : {Int32, Int64}
        { {vm.vcpus.to_i, 2}.min, {vm.ram_mb.to_i64, 2048_i64}.min }
      end
    end
  end
end
