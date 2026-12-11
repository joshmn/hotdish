module Hotdish
  module Web
    module Presenters
      class VMMove
        getter destination_reasons : Hash(Int64, String)
        getter problems : Array(String)
        getter shutdown_minutes : Int32

        def initialize(destinations : Array(Hotdish::VMs::Move::Destination), plan : Hotdish::VMs::Move::Plan?)
          @destination_reasons = destinations.to_h { |destination| {destination.id, VMPresenter.sentence(destination.reason)} }
          @problems = plan.try { |value| value.problems.map { |problem| VMPresenter.sentence(problem) } } || [] of String
          @shutdown_minutes = Hotdish::VMs::Service.shutdown_timeout.total_minutes.to_i
        end
      end
    end
  end
end
