require "../vms/errors"

module Hotdish
  module Firewalls
    Log = ::Log.for("firewalls")

    class Error < VMs::Error
    end

    class ValidationError < VMs::ValidationError
    end

    class NotFoundError < VMs::NotFoundError
    end

    class InUseError < Error
    end
  end
end
