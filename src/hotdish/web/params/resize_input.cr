module Hotdish
  module Web
    module Params
      class ResizeInput
        def resize(fields : Fields) : Resize
          Resize.new(
            vcpus: Params.int32(Params.text(fields, "vcpus", "cpu", "cpus"), "vCPUs"),
            ram_mb: Params.ram_mb(Params.text(fields, "ram_mb", "ram")),
            disk_gb: Params.disk_gb(Params.text(fields, "disk_gb", "disk")),
            restart: Params.bool(Params.text(fields, "restart"), false)
          )
        end
      end
    end
  end
end
