require "../vms/errors"

module Hotdish
  module PrivateNetworks
    Log = ::Log.for("private_networks")

    class Error < VMs::Error
    end

    class ValidationError < VMs::ValidationError
    end

    class NotFoundError < VMs::NotFoundError
    end

    class RefusedError < Error
    end
  end
end
