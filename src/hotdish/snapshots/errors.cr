require "../vms/errors"

module Hotdish
  module Snapshots
    Log = ::Log.for("snapshots")

    class Error < VMs::Error
    end

    class ValidationError < VMs::ValidationError
    end

    class NotFoundError < VMs::NotFoundError
    end

    class LimitError < Error
    end
  end
end
